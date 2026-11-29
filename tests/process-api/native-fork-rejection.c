// SPDX-License-Identifier: 0BSD
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <unistd.h>

#ifdef __wasi__
int main(void) {
    pid_t child = fork();
    if (child < 0) {
        fprintf(stderr, "native fork witness: fork errno=%d\n", errno);
        return 90;
    }
    if (!child) {
        char *argv[] = {"native-fork-rejection", NULL};
        execvp(argv[0], argv);
        fprintf(stderr, "native fork witness: exec errno=%d\n", errno);
        _Exit(95);
    }
    int status;
    if (waitpid(child, &status, 0) != child || !WIFEXITED(status)) return 91;
    return WEXITSTATUS(status);
}
#else
// Use the public symbols exported by the linked ios_system framework. The
// Apple SDK marks its own fork entry points unavailable on iOS.
extern pid_t command_fork(void) __asm("_fork");
extern pid_t command_vfork(void) __asm("_vfork");

int native_fork_rejection_main(int argc, char **argv) {
    (void)argc;
    (void)argv;
    errno = 0;
    pid_t first = command_fork();
    if (!first) _Exit(92);
    int first_error = errno;
    errno = 0;
    pid_t second = command_vfork();
    if (!second) _Exit(93);
    int second_error = errno;
    if (first != -1 || (first_error != ENOSYS && first_error != EAGAIN) ||
        second != -1 || (second_error != ENOSYS && second_error != EAGAIN)) {
        fprintf(stderr, "fork=%ld errno=%d; vfork=%ld errno=%d\n", (long)first, first_error, (long)second, second_error);
        return 94;
    }
    return fprintf(stdout, "process-native-fork-rejection-ok\n") < 0;
}
#endif
