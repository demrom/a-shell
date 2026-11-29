// SPDX-License-Identifier: 0BSD
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int signal_state(int inherited, void (*handler)(int)) {
    sigset_t mask;
    struct sigaction action;
    return !sigprocmask(SIG_BLOCK, NULL, &mask) && sigismember(&mask, SIGHUP) == inherited &&
        sigismember(&mask, SIGUSR1) == !inherited && !sigaction(SIGHUP, NULL, &action) &&
        action.sa_handler == handler && !sigaction(SIGUSR2, NULL, &action) && action.sa_handler == SIG_IGN;
}

#ifdef PROCESS_SETUP_IMAGE
int main(int argc, char **argv) {
    if (argc != 5 || fcntl(atoi(argv[1]), F_GETFD) != -1 || errno != EBADF ||
        fcntl(atoi(argv[4]), F_GETFD) != -1 || errno != EBADF) return 95;
    if (*argv[2] != '-') {
        pid_t pid = getpid();
        pid_t sid = *argv[2] == 's' ? pid : atoi(argv[3]);
        if (pid <= 0 || getpgid(0) != pid || getsid(0) != sid || !signal_state(0, SIG_DFL)) {
            fprintf(stderr, "child-setup: pid=%ld pgid=%ld sid=%ld expected sid=%ld reset=%d\n",
                    (long)pid, (long)getpgid(0), (long)getsid(0), (long)sid, signal_state(0, SIG_DFL));
            return 102;
        }
    }
    int fd = open("child-only", O_RDONLY);
    char byte;
    if (fd < 0 || read(fd, &byte, 1) != 1 || byte != 'C' || close(fd)) return 96;
    return puts("wasm-setup-ok") < 0;
}
#else
#include <spawn.h>
#include <sys/wait.h>
extern char **environ;

static int wait_for(pid_t child) {
    int status = -1;
    pid_t result;
    do { result = waitpid(child, &status, 0); } while (result < 0 && errno == EINTR);
    if (result != child || !WIFEXITED(status) || WEXITSTATUS(status)) {
        fprintf(stderr, "child-setup: wait=%ld status=%d errno=%d\n", (long)result, status, errno);
        return 1;
    }
    return 0;
}

static int setup_and_run(const char *mode, int input, int output) {
    int native_spawn = !strcmp(mode, "native-spawn");
    if (!native_spawn && chdir("setup-child")) return 92;
    if (!strcmp(mode, "native")) {
        if (close(input) || dup2(output, STDOUT_FILENO) != STDOUT_FILENO || close(output)) return 93;
        char *argv[] = {"dash", "-c", "current=$(pwd); test \"${current##*/}\" = setup-child && "
                        "read -r word < child-only && test \"$word\" = C && printf 'native-setup-ok\\n'", NULL};
        execvp(argv[0], argv);
        fprintf(stderr, "child-setup: execvp errno=%d\n", errno);
        return 94;
    }
    int with_attributes = !native_spawn && strcmp(mode, "wasm") != 0;
    pid_t pgid = getpgid(0), sid = getsid(0);
    char in[32], out[32], session[32];
    snprintf(in, sizeof(in), "%d", input);
    snprintf(out, sizeof(out), "%d", output);
    snprintf(session, sizeof(session), "%ld", (long)sid);
    char *args[] = {"./child-setup-image.wasm", out, with_attributes ? (char *)mode : "-", session, in, NULL};
    char *native[] = {"dash", "-c", "read -r word < setup-child/child-only && test \"$word\" = C && printf 'native-setup-ok\\n'", NULL};
    char **argv = native_spawn ? native : args;
    posix_spawnattr_t attributes;
    int error = posix_spawnattr_init(&attributes);
    if (error) return 97;
    if (with_attributes) {
        sigset_t mask, defaults;
        sigemptyset(&mask);
        sigaddset(&mask, SIGUSR1);
        sigemptyset(&defaults);
        sigaddset(&defaults, SIGHUP);
        short flags = (!strcmp(mode, "session") ? POSIX_SPAWN_SETSID : POSIX_SPAWN_SETPGROUP) |
                      POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF;
        error = posix_spawnattr_setflags(&attributes, flags);
        if (!error) error = posix_spawnattr_setpgroup(&attributes, 0);
        if (!error) error = posix_spawnattr_setsigmask(&attributes, &mask);
        if (!error) error = posix_spawnattr_setsigdefault(&attributes, &defaults);
        if (error) {
            fprintf(stderr, "child-setup: spawn attributes errno=%d\n", error);
            return 97;
        }
    }
    posix_spawn_file_actions_t actions;
    error = posix_spawn_file_actions_init(&actions);
    if (error) return 97;
    if (!error) error = posix_spawn_file_actions_addclose(&actions, input);
    if (!error) error = posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO);
    if (!error) error = posix_spawn_file_actions_addclose(&actions, output);
    pid_t child = -1;
    if (!error && !strcmp(mode, "pgroup")) {
        error = posix_spawnattr_setpgroup(&attributes, INT_MAX);
        if (!error) {
            int refused = posix_spawn(&child, argv[0], &actions, &attributes, argv, environ);
            // Preserve the runtime RED diagnostic; the old host rejects the trailer.
            error = refused == EPERM && child == -1 ? posix_spawnattr_setpgroup(&attributes, 0) : refused ?: EINVAL;
        }
    }
    if (!error) error = native_spawn ? posix_spawnp(&child, argv[0], &actions, NULL, argv, environ)
        : posix_spawn(&child, argv[0], &actions, with_attributes ? &attributes : NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attributes);
    if (error) {
        fprintf(stderr, "child-setup: posix_spawn errno=%d\n", error);
        return 97;
    }
    // The file actions affect only the spawned child, not this process.
    if (fcntl(input, F_GETFD) < 0 || fcntl(output, F_GETFD) < 0 || close(input) || close(output)) return 98;
    if (with_attributes && (getpgid(0) != pgid || getsid(0) != sid || !signal_state(1, SIG_IGN))) return 103;
    return wait_for(child);
}

static int check_child(const char *mode) {
    int report[2];
    if (pipe(report) || report[0] <= STDERR_FILENO || report[1] <= STDERR_FILENO) return 89;
    pid_t child = fork();
    if (child < 0) {
        fprintf(stderr, "child-setup: fork errno=%d\n", errno);
        return 90;
    }
    if (child == 0) _Exit(setup_and_run(mode, report[0], report[1]));
    if (fcntl(report[1], F_GETFD) < 0 || close(report[1])) return 91;
    char buffer[64];
    size_t count = 0;
    ssize_t bytes;
    do {
        bytes = read(report[0], buffer + count, sizeof(buffer) - count);
        if (bytes > 0) count += (size_t)bytes;
    } while ((bytes > 0 && count < sizeof(buffer)) || (bytes < 0 && errno == EINTR));
    if (close(report[0]) || wait_for(child)) return 99;
    const char *expected = !strncmp(mode, "native", 6) ? "native-setup-ok\n" : "wasm-setup-ok\n";
    if (bytes != 0 || count != strlen(expected) || memcmp(buffer, expected, count)) return 100;
    if (access("child-only", F_OK) != -1 || errno != ENOENT) return 101;
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 2 || (strcmp(argv[1], "native") && strcmp(argv[1], "wasm") &&
        strcmp(argv[1], "pgroup") && strcmp(argv[1], "session"))) return 2;
    if (!strcmp(argv[1], "pgroup") || !strcmp(argv[1], "session")) {
        sigset_t blocked;
        sigemptyset(&blocked);
        sigaddset(&blocked, SIGHUP);
        if (signal(SIGHUP, SIG_IGN) == SIG_ERR || signal(SIGUSR2, SIG_IGN) == SIG_ERR ||
            sigprocmask(SIG_BLOCK, &blocked, NULL) || !signal_state(1, SIG_IGN)) return 104;
    }
    int status = check_child(argv[1]);
    if (!status && !strcmp(argv[1], "native")) status = check_child("native-spawn");
    if (status) return status;
    if ((!strcmp(argv[1], "pgroup") || !strcmp(argv[1], "session")) && !signal_state(1, SIG_IGN)) return 105;
    return puts("process-child-setup-ok") < 0;
}
#endif
