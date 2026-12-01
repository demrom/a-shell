// SPDX-License-Identifier: 0BSD
#include <errno.h>
#include <spawn.h>
#include <stdio.h>
#include <sys/resource.h>
#include <sys/wait.h>

extern char **environ;

int main(void) {
    // The continued-status encoding does not make the broker emit an event.
    if (!WIFCONTINUED(0xffff) || WIFSIGNALED(0xffff) || WIFEXITED(0xffff) ||
        WIFSTOPPED(0xffff) || WIFCONTINUED(0) || WIFCONTINUED(0x137f) ||
        WIFCONTINUED(15)) return 6;
    char *args[] = {"sh", "-c", "exit 7", NULL};
    pid_t child;
    if (posix_spawnp(&child, args[0], NULL, NULL, args, environ)) return 1;
    struct rusage usage;
    int status = -123;
    if (wait3(&status, 0, &usage) != -1 || errno != ENOTSUP || status != -123) return 2;
    if (wait3(&status, WNOHANG, NULL) != 0 || status != -123) return 3;
    if (wait3(&status, 0, NULL) != child || !WIFEXITED(status) || WIFCONTINUED(status) || WEXITSTATUS(status) != 7) return 4;
    if (wait3(NULL, 0, NULL) != -1 || errno != ECHILD) return 5;
    return puts("process-wait3-ok") < 0;
}
