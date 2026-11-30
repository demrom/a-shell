// SPDX-License-Identifier: 0BSD
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static int fail(const char *operation) {
    fprintf(stderr, "process-resources: %s (errno=%d)\n", operation, errno);
    return 90;
}

static int mask_is(mode_t mask) {
    return umask(mask) == mask;
}

#ifdef PROCESS_RESOURCES_IMAGE
int main(int argc, char **argv) {
    if (argc != 3 || getpid() != atoi(argv[1])) return fail("exec PID");
    if (!mask_is(0200) || getpriority(PRIO_PROCESS, 0) != atoi(argv[2])) return fail("exec resources");
    int fd = open("masked-file", O_WRONLY | O_CREAT | O_EXCL, 0600);
    // Preview 1 filestat does not expose permission bits. The shell checks
    // the mode of this same file after the worker exits.
    if (fd < 0 || close(fd)) return fail("create file under the inherited mask");
    return puts("process-resources-ok") < 0;
}
#else
int main(int argc, char **argv) {
    int expect_denial = argc == 2 && !strcmp(argv[1], "expect-priority-eperm");
    if (argc != 1 && !expect_denial) return fail("arguments");
    errno = 0;
    if (umask(077) == (mode_t)-1) return fail("root umask");
    pid_t child = fork();
    if (child < 0) return fail("fork");
    if (child == 0) {
        if (!mask_is(077) || umask(0200) != 077) _Exit(fail("fork mask"));
        errno = 0;
        int priority = getpriority(PRIO_PROCESS, 0);
        if (errno || priority >= 19) _Exit(fail("read initial worker priority"));
        int changed = setpriority(PRIO_PROCESS, 0, priority + 1);
        int expected_priority = priority + (expect_denial ? 0 : 1);
        if (expect_denial ? (changed != -1 || errno != EPERM) : changed != 0)
            _Exit(fail("change worker priority"));
        errno = 0;
        if (getpriority(PRIO_PROCESS, 0) != expected_priority || errno) _Exit(fail("read worker priority"));
        errno = 0;
        if (setpriority(PRIO_PROCESS, 0, 21) != -1 || errno != EINVAL)
            _Exit(fail("out-of-range priority"));
        char pid[24], nice[24];
        snprintf(pid, sizeof(pid), "%d", (int)getpid());
        snprintf(nice, sizeof(nice), "%d", expected_priority);
        char *args[] = {"process-resources-image", pid, nice, NULL};
        execv("./process-resources-image", args);
        _Exit(fail("exec"));
    }
    int status;
    if (waitpid(child, &status, 0) != child || !WIFEXITED(status)) return fail("wait");
    if (!mask_is(077)) return fail("parent mask changed");
    return WEXITSTATUS(status);
}
#endif
