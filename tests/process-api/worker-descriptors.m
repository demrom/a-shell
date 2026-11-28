// SPDX-License-Identifier: 0BSD
#import "../../native-deps/herdr-parallel-port/PaneWire.h"
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <unistd.h>

int main(int argc, const char **argv) {
    if (argc != 2) return 64;
    char *path = strdup(argv[1]);
    if (!path) return 65;
    int fd = mkstemp(path);
    if (fd < 0 || unlink(path) || write(fd, "abcdef", 6) != 6 || lseek(fd, 1, SEEK_SET) != 1 ||
        fcntl(fd, F_SETFL, O_NONBLOCK)) return 66;
    free(path);
    int alias = dup(fd);
    if (alias < 0) return 67;
    herdr_process_descriptor source[] = {{fd, 7, FD_CLOEXEC}, {alias, 8, 0}};
    herdr_process_descriptor result[] = {{-1, -1, -1}, {-1, -1, -1}};
    source[1].slot = 7;
    if (herdr_copy_process_descriptors(source, 2, result) != EINVAL || result[0].fd != -1 || result[1].fd != -1) return 68;
    source[1].slot = 8;
    int firstFree = dup(fd);
    if (firstFree < 0 || close(firstFree)) return 69;
    source[1].fd = firstFree;
    if (herdr_copy_process_descriptors(source, 2, result) != EBADF || result[0].fd != -1 || result[1].fd != -1) return 70;
    source[1].fd = alias;
    struct rlimit original;
    if (getrlimit(RLIMIT_NOFILE, &original)) return 71;
    struct rlimit restricted = original;
    restricted.rlim_cur = (rlim_t)firstFree + 1;
    if (setrlimit(RLIMIT_NOFILE, &restricted)) return 71;
    int error = herdr_copy_process_descriptors(source, 2, result);
    if (setrlimit(RLIMIT_NOFILE, &original)) return 71;
    int stillFree = dup(fd);
    if (error != EMFILE || stillFree != firstFree || close(stillFree) || result[0].fd != -1 || result[1].fd != -1) return 71;
    if (herdr_copy_process_descriptors(source, 2, result)) return 72;
    if (result[0].fd == result[1].fd || result[0].slot != 7 || result[1].slot != 8 ||
        result[0].flags != FD_CLOEXEC || result[1].flags != 0) return 73;
    char first = 0, second = 0;
    if (fcntl(result[0].fd, F_GETFD) != FD_CLOEXEC || fcntl(result[1].fd, F_GETFD) != FD_CLOEXEC ||
        !(fcntl(result[0].fd, F_GETFL) & O_NONBLOCK) || !(fcntl(result[1].fd, F_GETFL) & O_NONBLOCK) ||
        read(result[0].fd, &first, 1) != 1 || read(result[1].fd, &second, 1) != 1 ||
        first != 'b' || second != 'c' || lseek(fd, 0, SEEK_CUR) != 3) return 74;
    if (close(result[0].fd) || close(result[1].fd)) return 75;
    NSFileHandle *handle = [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:NO];
    int channel = -1, errors = -1;
    if (herdr_copy_pane_channels(handle, nil, YES, &channel, &errors) != EPROTO || channel != -1 || errors != -1) return 76;
    if (herdr_copy_pane_channels(handle, nil, NO, &channel, &errors) || errors != -1) return 77;
    if (fcntl(channel, F_GETFD) != FD_CLOEXEC || read(channel, &first, 1) != 1 || first != 'd') return 78;
    if (close(channel) || close(fd) || close(alias)) return 79;
    return puts("process-worker-descriptors-ok") < 0;
}
