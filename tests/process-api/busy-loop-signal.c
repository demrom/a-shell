// SPDX-License-Identifier: 0BSD
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static volatile sig_atomic_t delivered;

static void record_signal(int signal_number) { delivered = signal_number; }

static int64_t monotonic_ns(void) {
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now)) return -1;
    return INT64_C(1000000000) * now.tv_sec + now.tv_nsec;
}

static int wait_step(void) {
    struct timespec interval = {.tv_nsec = 10000000};
    while (nanosleep(&interval, &interval)) if (errno != EINTR) return -1;
    return 0;
}

static _Noreturn void busy_child(int ready) {
    struct sigaction action = {.sa_handler = record_signal};
    sigset_t signals;
    if (sigemptyset(&signals) || sigaddset(&signals, SIGINT) || sigaddset(&signals, SIGTERM) ||
        sigemptyset(&action.sa_mask) || sigaction(SIGINT, &action, NULL) || sigaction(SIGTERM, &action, NULL) ||
        sigprocmask(SIG_UNBLOCK, &signals, NULL) || write(ready, "R", 1) != 1) _exit(80);
    // The observable volatile read keeps this loop alive without polling a host import.
    while (delivered == 0) { }
    _exit(delivered == SIGINT ? 81 : delivered == SIGTERM ? 82 : 83);
}

static int exercise(int signal_number, int expected) {
    int ready[2];
    if (pipe(ready)) return 90;
    pid_t child = fork();
    if (!child) {
        close(ready[0]);
        busy_child(ready[1]);
    }
    close(ready[1]);
    if (child < 0) { close(ready[0]); return 91; }
    int status, failure = 92, reaped = 0;
    char marker;
    ssize_t count;
    do { count = read(ready[0], &marker, 1); } while (count < 0 && errno == EINTR);
    close(ready[0]);
    if (count != 1 || marker != 'R') goto cleanup;
    // Let the already started child leave the readiness write before signaling it.
    for (int i = 0; i < 5; ++i) if (wait_step()) goto cleanup;
    const int64_t sent = monotonic_ns();
    const int64_t bound = INT64_C(2000000000);
    failure = 93;
    if (sent < 0 || kill(child, signal_number)) goto cleanup;
    failure = 94;
    for (;;) {
        const int64_t elapsed = monotonic_ns() - sent;
        if (elapsed < 0 || elapsed >= bound) break;
        pid_t result = waitpid(child, &status, WNOHANG);
        if (result == child) {
            reaped = 1;
            if (!WIFEXITED(status) || WEXITSTATUS(status) != expected) {
                fprintf(stderr, "signal %d: unexpected wait status %#x\n", signal_number, (unsigned)status);
                failure = 95;
                break;
            }
            const int64_t observed = monotonic_ns() - sent;
            if (observed < 0 || observed >= bound) break;
            printf("signal %d handler exit %d in %lld ns\n", signal_number, expected, (long long)observed);
            return 0;
        }
        if ((result < 0 && errno != EINTR) || wait_step()) break;
    }
cleanup:
    if (!reaped) {
        (void)kill(child, SIGKILL);
        while (waitpid(child, &status, 0) < 0 && errno == EINTR) { }
    }
    return failure;
}

int main(void) {
    const int interrupt = exercise(SIGINT, 81);
    const int terminate = exercise(SIGTERM, 82);
    if (!interrupt && !terminate) puts("process-busy-loop-signal-ok");
    return interrupt ? interrupt : terminate;
}
