// SPDX-License-Identifier: 0BSD
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <unistd.h>

extern char **environ;

int main(int argc, char **argv) {
    if (argc != 2 || strcmp(argv[0], "literal 'argv zero'") || argv[1][0]) return 91;
    if (!environ[0] || strcmp(environ[0], "REPEATED=one") || !environ[1] || strcmp(environ[1], "REPEATED=two") || environ[2]) return 92;
    if (close(0) != -1 || errno != EBADF || close(3) != -1 || errno != EBADF || close(5) != -1 || errno != EBADF) return 93;
    char byte;
    int fd = open("cwd-witness", O_RDONLY);
    if (fd < 0 || read(fd, &byte, 1) != 1 || byte != 'R' || close(fd)) return 94;
    if (read(1, &byte, 1) != -1 || errno != EBADF || write(1, "B", 1) != 1) return 95;
    int marker = open("worker-entered", O_WRONLY | O_CREAT | O_EXCL, 0600);
    return marker >= 0 && write(marker, "B", 1) == 1 && close(marker) == 0 ? 127 : 96;
}
