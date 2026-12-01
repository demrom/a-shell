// SPDX-License-Identifier: 0BSD
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <inttypes.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifdef __wasi__
#ifndef WUNTRACED
#define WUNTRACED 2
#endif
#ifndef WCONTINUED
#define WCONTINUED 8
#endif
#ifndef WIFSTOPPED
#define WIFSTOPPED(status) (((status) & 0xff) == 0x7f)
#define WSTOPSIG(status) (((status) >> 8) & 0xff)
#endif
#ifndef WIFCONTINUED
#define WIFCONTINUED(status) ((status) == 0xffff)
#endif
#endif

struct tick { uint64_t sequence, wall_ms; };
static uint64_t now(void) {
    struct timespec t;
    // JavaScript performance clocks have different time origins in the host
    // realm and the fork executor. Use a shared wall-clock epoch here.
    if (clock_gettime(CLOCK_REALTIME, &t)) return 0;
    return (uint64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}
static void pause_ms(long elapsed) {
    struct timespec request = {.tv_nsec = elapsed * 1000000};
    while (nanosleep(&request, &request) != 0 && errno == EINTR) {}
}
static pid_t wait_retry(pid_t pid, int *status, int flags) {
    pid_t result;
    do { result = waitpid(pid, status, flags); } while (result < 0 && errno == EINTR);
    return result;
}

int main(void) {
    int output[2], status, stage = 90;
    if (pipe(output)) return stage;
    pid_t child = fork();
    if (child < 0) return stage;
    if (child == 0) {
        close(output[0]);
        for (uint64_t i = 1; i <= 16; i++) {
            struct tick tick = {i, now()};
            if (!tick.wall_ms || write(output[1], &tick, sizeof(tick)) != sizeof(tick)) _exit(72);
            pause_ms(20);
        }
        _exit(17);
    }
    close(output[1]);
    struct tick first, tick;
    if (read(output[0], &first, sizeof(first)) != sizeof(first) || first.sequence != 1) goto failed;
    stage = 91;
    if (kill(child, SIGSTOP) || wait_retry(child, &status, WUNTRACED) != child ||
        !WIFSTOPPED(status) || WSTOPSIG(status) != SIGSTOP) goto failed;
    uint64_t stopped = now();
    // A liveness probe must succeed without waiting for the stopped guest.
    stage = 95;
    if (kill(child, 0) != 0) goto failed;
    pause_ms(400);
    uint64_t resumed = now();
    stage = 92;
    if (!stopped || resumed < stopped + 350 || kill(child, SIGCONT) ||
        wait_retry(child, &status, WCONTINUED) != child || !WIFCONTINUED(status)) goto failed;
    stage = 93;
    uint64_t before = first.wall_ms, after = 0;
    for (uint64_t i = 2; i <= 16; i++) {
        if (read(output[0], &tick, sizeof(tick)) != sizeof(tick) || tick.sequence != i) goto failed;
        if (tick.wall_ms >= stopped + 60 && tick.wall_ms < resumed - 60) goto failed;
        if (tick.wall_ms < stopped + 60) before = tick.wall_ms;
        else if (!after && tick.wall_ms >= resumed - 60) after = tick.wall_ms;
    }
    close(output[0]);
    if (wait_retry(child, &status, 0) != child || !WIFEXITED(status) || WEXITSTATUS(status) != 17 ||
        !after || after < before + 230) {
        fprintf(stderr, "missing gap: before=%" PRIu64 " stopped=%" PRIu64 " continued=%" PRIu64 " after=%" PRIu64 "\n", before, stopped, resumed, after);
        return 94;
    }
    printf("process-wait-job-progress-ok gap_ms=%" PRIu64 " ticks=16\n", after - before);
    return 0;
failed:
    fprintf(stderr, "process wait-job progress stage=%d errno=%d\n", stage, errno);
    close(output[0]);
    (void)kill(child, SIGKILL);
    (void)wait_retry(child, &status, 0);
    return stage;
}
