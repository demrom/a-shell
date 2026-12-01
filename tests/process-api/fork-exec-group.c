// SPDX-License-Identifier: 0BSD
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#if defined(PROCESS_TEST_KILLPG) && !defined(__wasi__)
// Keep native baseline probes linkable; WASI callers use the overlay's public header.
extern int killpg(pid_t, int) __attribute__((weak));
#endif

int main(void) {
    int ready[2], hold[2];
    if (pipe(ready) || pipe(hold)) return 89;
    pid_t child = fork();
    if (child < 0) {
        int error = errno;
        fprintf(stderr, "process-fork-exec-group: fork errno=%d\n", error);
        return 90;
    }
    if (!child) {
#ifdef PROCESS_TEST_KILLPG
        if (setsid() != getpid() || getsid(0) != getpid()) _exit(91);
#else
        if (setpgid(0, 0)) _exit(91);
#endif
        if (getpgrp() != getpid() || close(ready[0]) || close(hold[1]) ||
            dup2(ready[1], STDOUT_FILENO) != STDOUT_FILENO || close(ready[1]) ||
            dup2(hold[0], STDIN_FILENO) != STDIN_FILENO || close(hold[0])) _exit(91);
        char *args[] = {"dash", "-c", "printf R; read unused", NULL};
        execvp(args[0], args);
        _exit(92);
    }
    // The worker marker proves exec and pipe setup happened before signaling.
    if (close(ready[1]) || close(hold[0])) return 92;
    char marker;
    ssize_t count;
    do { count = read(ready[0], &marker, 1); } while (count < 0 && errno == EINTR);
    int member = count == 1 && marker == 'R' && getpgid(child) == child && kill(-child, 0) == 0;
    close(ready[0]);
    const struct timespec delay = {0, 10000000};
#if defined(PROCESS_TEST_KILLPG) && defined(__wasi__)
    int delivered = member && killpg(child, SIGTERM) == 0;
#elif defined(PROCESS_TEST_KILLPG)
    int delivered = member && killpg && killpg(child, SIGTERM) == 0;
#else
    int delivered = member && kill(-child, SIGTERM) == 0;
#endif
    // Reap using the group selector. If a baseline failed earlier, cancel the
    // fixture's own child by PID, never an unrelated or host process group.
    if (!delivered) kill(child, SIGKILL);
    int status = -1;
    pid_t observed = 0;
    for (unsigned int i = 0; i < 300 && !observed; ++i) {
        observed = waitpid(delivered ? -child : child, &status, WNOHANG);
        if (observed < 0 && errno == EINTR) observed = 0;
        if (!observed) nanosleep(&delay, NULL);
    }
    int wait_error = observed < 0 ? errno : 0;
    close(hold[1]);
    if (!delivered || observed != child || !WIFSIGNALED(status) || WTERMSIG(status) != SIGTERM) {
        fprintf(stderr, "process-fork-exec-group: child=%ld group=%d delivered=%d wait=%ld status=%d errno=%d\n",
                (long)child, member, delivered, (long)observed, status, wait_error);
        return 93;
    }
    if (waitpid(-child, NULL, WNOHANG) != -1 || errno != ECHILD) return 94;
#ifdef PROCESS_TEST_KILLPG
    return puts("process-fork-killpg-ok") < 0;
#else
    return puts("process-fork-exec-group-ok") < 0;
#endif
}
