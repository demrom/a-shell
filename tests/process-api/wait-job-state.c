// SPDX-License-Identifier: 0BSD
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <sys/wait.h>
#include <unistd.h>

// The current WASI overlay omits these public names. Exercise the Linux-style
// numeric option and status encoding proposed for that overlay, without hiding
// a missing feature by retrying waitpid without options.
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

static pid_t wait_retry(pid_t child, int *status, int options) {
    pid_t result;
    do { result = waitpid(child, status, options); } while (result < 0 && errno == EINTR);
    return result;
}

int main(void) {
    int ready[2], release[2], status, result = 90, reaped = 0;
    if (pipe(ready) || pipe(release)) return 90;
    pid_t child = fork();
    if (child < 0) return 90;
    if (child == 0) {
        char message;
        close(ready[0]);
        close(release[1]);
        if (write(ready[1], "R", 1) != 1 || read(release[0], &message, 1) != 1) _exit(73);
        _exit(message == 'Q' ? 17 : 74);
    }
    close(ready[1]);
    close(release[0]);
    char marker;
    if (read(ready[0], &marker, 1) != 1 || marker != 'R') goto cleanup;
    result = 91;
    if (wait_retry(child, &status, WNOHANG | WUNTRACED) != 0) {
        fprintf(stderr, "WNOHANG|WUNTRACED on live child: errno=%d\n", errno);
        goto cleanup;
    }
    result = 92;
    if (kill(child, SIGSTOP) || wait_retry(child, &status, WUNTRACED) != child ||
        !WIFSTOPPED(status) || WSTOPSIG(status) != SIGSTOP) goto cleanup;
    result = 93;
    if (kill(child, SIGCONT) || wait_retry(child, &status, WCONTINUED) != child ||
        !WIFCONTINUED(status)) goto cleanup;
    result = 94;
    if (write(release[1], "Q", 1) != 1 || wait_retry(child, &status, 0) != child) goto cleanup;
    reaped = 1;
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 17) goto cleanup;
    puts("process-wait-job-state-ok");
    result = 0;
cleanup:
    close(ready[0]);
    close(release[1]);
    if (!reaped) {
        (void)kill(child, SIGKILL);
        (void)wait_retry(child, &status, 0);
    }
    return result;
}
