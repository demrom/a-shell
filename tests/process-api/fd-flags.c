// SPDX-License-Identifier: 0BSD
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>
#ifdef __wasi__
#include <wasi/api.h>
#endif

int main(void) {
    int pair[2];
    if (pipe(pair)) return 90;
    int source = pair[1], alias = 50;
    if (fcntl(source, F_GETFD) != 0) return 91;
    if (fcntl(source, F_SETFD, FD_CLOEXEC) || fcntl(source, F_GETFD) != FD_CLOEXEC) return 92;
    if (dup2(source, source) != source || fcntl(source, F_GETFD) != FD_CLOEXEC) return 93;
    if (dup2(source, alias) != alias || fcntl(alias, F_GETFD) != 0) return 94;
    if (fcntl(alias, F_SETFD, FD_CLOEXEC) || close(alias)) return 95;
    if (fcntl(alias, F_GETFD) != -1 || errno != EBADF) return 96;
    if (dup2(source, alias) != alias || fcntl(alias, F_GETFD) != 0) return 97;
    if (fcntl(source, F_SETFD, 0) || fcntl(source, F_GETFD) != 0) return 98;
#ifdef __wasi__
    if (fcntl(source, F_SETFD, FD_CLOEXEC) || __wasi_fd_renumber(source, alias)) return 99;
    if (fcntl(alias, F_GETFD) != FD_CLOEXEC || fcntl(source, F_GETFD) != -1 || errno != EBADF) return 100;
#else
    if (close(source)) return 99;
#endif
    if (close(alias) || close(pair[0])) return 101;
    return puts("process-fd-flags-ok") < 0;
}
