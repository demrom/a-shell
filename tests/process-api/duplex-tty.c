// SPDX-License-Identifier: 0BSD
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static int check(int fd, int access, int terminal) {
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || (flags & O_ACCMODE) != access || !!isatty(fd) != terminal) {
        fprintf(stderr, "fd %d: flags=%d, isatty=%d; expected access=%d, isatty=%d\n",
                fd, flags, isatty(fd), access, terminal);
        return 1;
    }
    return 0;
}

int main(int argc, char **argv) {
    int redirected = argc == 2 && !strcmp(argv[1], "redirected");
    if (check(STDIN_FILENO, redirected ? O_RDONLY : O_RDWR, !redirected)) return 1;
    if (check(STDOUT_FILENO, O_RDWR, 1)) return 2;
    int fd = open("/dev/tty", O_RDWR | O_NOCTTY);
    if (fd < 0) {
        perror("open /dev/tty");
        return 3;
    }
    if (check(fd, O_RDWR, 1)) return 4;
    pid_t foreground = tcgetpgrp(STDOUT_FILENO);
    if (foreground <= 0 || tcgetpgrp(fd) != foreground) return 5;
    int duplicate = dup(fd);
    if (duplicate < 0 || close(fd) < 0 || check(duplicate, O_RDWR, 1)) return 6;
    static const char marker[] = "duplex-tty-ok\n";
    if (write(duplicate, marker, sizeof(marker) - 1) != sizeof(marker) - 1 || close(duplicate) < 0) return 7;
    return 0;
}
