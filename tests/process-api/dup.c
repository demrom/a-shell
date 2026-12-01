// SPDX-License-Identifier: 0BSD
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>

int main(void) {
    int first[2], second[2];
    if (pipe(first) || pipe(second)) return 1;
    if (fcntl(second[1], F_SETFD, FD_CLOEXEC) || close(first[1])) return 2;
    if (fcntl(second[1], F_DUPFD, -1) != -1 || errno != EINVAL) return 9;
    int high = fcntl(second[1], F_DUPFD, 10);
    if (high != 10 || fcntl(high, F_GETFD) != 0) return 10;
    int cloexec = fcntl(second[1], F_DUPFD_CLOEXEC, 10);
    if (cloexec != 11 || fcntl(cloexec, F_GETFD) != FD_CLOEXEC) return 11;
    if (close(high) || close(cloexec)) return 12;
    int alias = dup(second[1]);
    if (alias != first[1]) return 3;
    if (fcntl(alias, F_GETFD) != 0 || fcntl(second[1], F_GETFD) != FD_CLOEXEC) return 4;
    if (close(second[1]) || write(alias, "D", 1) != 1 || close(alias)) return 5;
    if (dup(alias) != -1 || errno != EBADF) return 6;
    char value;
    if (read(second[0], &value, 1) != 1 || value != 'D' || read(second[0], &value, 1) != 0) return 7;
    if (close(first[0]) || close(second[0])) return 8;
    return puts("process-dup-ok") < 0;
}
