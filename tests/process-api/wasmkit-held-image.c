// SPDX-License-Identifier: 0BSD
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <unistd.h>

extern char **environ;

int main(int argc, char **argv) {
    if (argc != 3 || strcmp(argv[0], "literal 'argv zero'") || argv[1][0] || strcmp(argv[2], "quoted ; $HOME")) return 90;
    const char *expected[] = {"TYPED_ARGUMENT=value 'with quotes'", "TYPED_EXACT_FDS=1", "TYPED_HELD_IMAGE=1", "REPEATED=one", "REPEATED=two"};
    for (unsigned i = 0; i < sizeof(expected) / sizeof(expected[0]); i++) {
        if (!environ[i] || strcmp(environ[i], expected[i])) return 91;
    }
    if (environ[5]) return 92;
    if (close(0) != -1 || errno != EBADF || close(2) != -1 || errno != EBADF) return 93;
    int witness = open("cwd-witness", O_RDONLY);
    char byte;
    if (witness < 0 || read(witness, &byte, 1) != 1 || byte != 'R' || close(witness)) return 94;
    if (lseek(1, 0, SEEK_CUR) != 1 || write(1, "W", 1) != 1) return 95;
    if (read(50, &byte, 1) != 1 || byte != 'C') return 96;
    int marker = open("worker-entered", O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (marker < 0 || write(marker, "B", 1) != 1 || close(marker)) return 97;
    return 127;
}
