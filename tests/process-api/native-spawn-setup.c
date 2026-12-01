// SPDX-License-Identifier: 0BSD
#include <errno.h>
#include <stdio.h>
#include <unistd.h>
#include <sys/wait.h>

#ifdef __wasi__
int main(void) {
    pid_t child = fork();
    if (child < 0) return 80;
    if (!child) {
        char *argv[] = {"native-spawn-setup", NULL};
        execvp(argv[0], argv);
        fprintf(stderr, "native-spawn-setup: execvp errno=%d\n", errno);
        _exit(81);
    }
    int status;
    if (waitpid(child, &status, 0) != child || !WIFEXITED(status)) return 82;
    return WEXITSTATUS(status);
}
#else
#include <dlfcn.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "ios_spawn.h"

extern __thread FILE *thread_stdout, *thread_stderr;
extern char **environ;

static int reject(const char *step, int error) {
    fprintf(thread_stderr, "native-spawn-setup: %s error=%d\n", step, error);
    return 90;
}

// Bind public POSIX names in the installed command runtime, rather than a
// Darwin import fixed at link time. Reuse this exact framework for RED/GREEN.
struct process_api {
    pid_t (*pid)(void);
    pid_t (*group)(pid_t);
    pid_t (*session)(pid_t);
    int (*signal_group)(pid_t, int);
    int (*signal)(pid_t, int);
    pid_t (*wait)(pid_t, int *, int);
};

static int process_api(struct process_api *api) {
    void *ios = dlopen("@rpath/ios_system.framework/ios_system", RTLD_LAZY | RTLD_NOLOAD);
    if (!ios) return 0;
    *api = (struct process_api){dlsym(ios, "getpid"), dlsym(ios, "getpgid"), dlsym(ios, "getsid"),
        dlsym(ios, "killpg"), dlsym(ios, "kill"), dlsym(ios, "waitpid")};
    dlclose(ios);
    return api->pid && api->group && api->session && api->signal_group && api->signal && api->wait;
}

static int observe_signals(int child) {
    sigset_t blocked;
    struct sigaction action;
    return !pthread_sigmask(SIG_SETMASK, NULL, &blocked) && sigismember(&blocked, SIGUSR1) == child &&
        sigismember(&blocked, SIGUSR2) == !child && !sigaction(SIGUSR2, NULL, &action) &&
        action.sa_handler == (child ? SIG_DFL : SIG_IGN) && !sigaction(SIGALRM, NULL, &action) &&
        action.sa_handler == SIG_IGN;
}

static int child_main(const struct process_api *api, const char *mode, pid_t inherited_session) {
    pid_t pid = api->pid();
    pid_t group = api->group(0), session = api->session(0);
    pid_t expected_session = *mode == 's' ? pid : inherited_session;
    if (pid < 128 || group != pid || session != expected_session || !observe_signals(1)) {
        fprintf(thread_stderr, "native child: pid=%d group=%d session=%d expected=%d signals=%d\n",
                pid, group, session, expected_session, observe_signals(1));
        return 91;
    }
    if (fputc('R', thread_stdout) < 0 || fflush(thread_stdout)) return reject("ready", errno);
    if (*mode == 'g') {
        // If group delivery is broken, exit on our own rather than stranding a worker.
        const struct timespec deadline = {.tv_sec = 10};
        nanosleep(&deadline, NULL);
        return 92;
    }
    return 0;
}

static int launch(const struct process_api *api, int group) {
    pid_t parent_group = api->group(0), parent_session = api->session(0), child = -1;
    int report[2];
    if (pipe(report)) return reject("pipe", errno);
    char session[32];
    snprintf(session, sizeof(session), "%d", parent_session);
    char *argv[] = {"native-spawn-setup", group ? "group" : "session", session, NULL};
    sigset_t mask, defaults;
    sigemptyset(&mask);
    sigaddset(&mask, SIGUSR1);
    sigemptyset(&defaults);
    sigaddset(&defaults, SIGUSR2);
    posix_spawnattr_t attributes;
    ios_posix_spawn_file_actions_t actions;
    int error = posix_spawnattr_init(&attributes);
    if (error) return reject("spawnattr_init", error);
    ios_posix_spawn_file_actions_init(&actions);
    if (!(error = posix_spawnattr_setflags(&attributes, (group ? POSIX_SPAWN_SETPGROUP : POSIX_SPAWN_SETSID) |
              POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)) &&
        !(error = posix_spawnattr_setpgroup(&attributes, 0)) &&
        !(error = posix_spawnattr_setsigmask(&attributes, &mask)) &&
        !(error = posix_spawnattr_setsigdefault(&attributes, &defaults)) &&
        !(error = ios_posix_spawn_file_actions_adddup2(&actions, report[1], STDOUT_FILENO)) &&
        !(error = ios_posix_spawn_file_actions_addclose(&actions, report[0])) &&
        !(error = ios_posix_spawn_file_actions_addclose(&actions, report[1]))) {
        error = ios_posix_spawn(&child, argv[0], &actions, &attributes, argv, environ);
    }
    ios_posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attributes);
    int preserved = fcntl(report[0], F_GETFD) >= 0 && fcntl(report[1], F_GETFD) >= 0;
    int closed = close(report[1]);
    if (error || child < 128 || closed || !preserved) { close(report[0]); return reject("posix_spawn", error ?: errno); }
    struct pollfd ready = {.fd = report[0], .events = POLLIN};
    char marker = 0;
    int received = poll(&ready, 1, 5000) == 1 && read(report[0], &marker, 1) == 1 && marker == 'R';
    close(report[0]);
    if (!received) return reject("child readiness", errno);
    int status = -1;
    if (group && api->wait(-child, &status, WNOHANG) != 0) return reject("waitpid(WNOHANG)", errno);
    if (group == 1 && api->signal_group(child, SIGKILL)) return reject("killpg(SIGKILL)", errno);
    if (group == 2 && api->signal(-child, SIGKILL)) return reject("kill(-pgid, SIGKILL)", errno);
    pid_t waited;
    if (group) {
        do { waited = api->wait(-child, &status, 0); } while (waited == -1 && errno == EINTR);
    } else {
        struct rusage usage;
        int available = 0;
        waited = ios_wait4(child, &status, 0, &usage, &available);
        if (waited == child && (!available || usage.ru_maxrss <= 0)) return reject("wait4 usage", EINVAL);
    }
    if (waited < 0) return reject(group ? "group waitpid" : "wait4", errno);
    if (waited != child || (group ? !WIFSIGNALED(status) || WTERMSIG(status) != SIGKILL :
                                      !WIFEXITED(status) || WEXITSTATUS(status) != 0)) return reject("wait status", status);
    if (api->wait(child, &status, WNOHANG) != -1 || errno != ECHILD) return reject("second waitpid", errno);
    if (api->group(0) != parent_group || api->session(0) != parent_session || !observe_signals(0))
        return reject("parent changed", EINVAL);
    return 0;
}

int native_spawn_setup_main(int argc, char **argv) {
    struct process_api api;
    if (!process_api(&api)) return reject("POSIX symbols", ENOSYS);
    if (argc == 3) return child_main(&api, argv[1], (pid_t)strtol(argv[2], NULL, 10));
    if (argc != 1) return EINVAL;
    sigset_t initial, parent;
    struct sigaction ignored = {.sa_handler = SIG_IGN}, old, old_alarm;
    sigemptyset(&ignored.sa_mask);
    sigemptyset(&parent);
    sigaddset(&parent, SIGUSR2);
    if (sigaction(SIGUSR2, &ignored, &old) || sigaction(SIGALRM, &ignored, &old_alarm) ||
        pthread_sigmask(SIG_SETMASK, &parent, &initial)) return reject("parent signal setup", errno);
    int result = !observe_signals(0) ? reject("parent control", EINVAL) : launch(&api, 0);
    if (!result) result = launch(&api, 1);
    if (!result) result = launch(&api, 2);
    if (!result) {
        char *args[] = {"native-spawn-setup", NULL};
        posix_spawnattr_t unsupported;
        pid_t child = -1;
        int error = posix_spawnattr_init(&unsupported);
        if (!error) {
            error = posix_spawnattr_setflags(&unsupported, POSIX_SPAWN_RESETIDS);
            if (!error && (ios_posix_spawn(&child, args[0], NULL, &unsupported, args, environ) != EINVAL || child != -1))
                error = EPROTO;
            posix_spawnattr_destroy(&unsupported);
        }
        if (error) result = reject("unsupported RESETIDS", error);
    }
    pthread_sigmask(SIG_SETMASK, &initial, NULL);
    sigaction(SIGUSR2, &old, NULL);
    sigaction(SIGALRM, &old_alarm, NULL);
    if (result) return result;
    return fputs("process-native-spawn-setup-ok\n", thread_stdout) < 0;
}
#endif
