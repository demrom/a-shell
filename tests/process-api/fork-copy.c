// SPDX-License-Identifier: 0BSD
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static volatile int global;

int main(void) {
    int pipefd[2];
    if (pipe(pipefd)) return 89;
    volatile int stack = 2;
    volatile int *heap = malloc(sizeof(*heap));
    if (!heap) return 89;
    *heap = 3;
    global = 1;
    pid_t child = fork();
    if (child < 0) {
        int error = errno;
        fprintf(stderr, "process-fork-copy: fork errno=%d\n", error);
        return 90;
    }
    if (!child) {
        if (close(pipefd[0]) || global != 1 || stack != 2 || *heap != 3) _exit(91);
        global = 4;
        stack = 5;
        *heap = 6;
        char byte = 'A' + global + stack + *heap;
        if (write(pipefd[1], &byte, 1) != 1 || close(pipefd[1])) _exit(92);
        _exit(3);
    }
    if (close(pipefd[1])) return 93;
    int status = -1;
    pid_t observed = 0;
    const struct timespec delay = {0, 10000000};
    // Bound the pre-fix ghost-PID case without assuming the parent can signal it.
    for (unsigned int i = 0; i < 500 && observed == 0; ++i) {
        observed = waitpid(child, &status, WNOHANG);
        if (observed < 0 && errno == EINTR) observed = 0;
        if (!observed) nanosleep(&delay, NULL);
    }
    if (observed != child || !WIFEXITED(status) || WEXITSTATUS(status) != 3) {
        fprintf(stderr, "process-fork-copy: child=%ld wait=%ld status=%d\n", (long)child, (long)observed, status);
        return 94;
    }
    char byte;
    if (read(pipefd[0], &byte, 1) != 1 || byte != 'P' || close(pipefd[0])) return 95;
    if (global != 1 || stack != 2 || *heap != 3) return 96;
    free((void *)heap);
    return puts("process-fork-copy-ok") < 0;
}
