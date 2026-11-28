#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <wasi/api.h>

#define PROCESS_CWD INT32_MAX

extern char **environ;

int main(int argc, char **argv) {
    if (argc != 3 || strcmp(argv[0], "literal 'argv[0]'") || argv[1][0] ||
        strcmp(argv[2], "space \"quoted\"")) return 95;
    const char *value = getenv("EXEC_AT_PROBE");
    if (!value || strcmp(value, "explicit value") || getenv("EXEC_AT_OLD")) return 96;
    if (!environ || !environ[0] || !environ[1] || !environ[2] ||
        strcmp(environ[0], "EXEC_AT_PROBE=explicit value") || strcmp(environ[1], "EXEC_AT_ORDER=") ||
        strcmp(environ[2], "EXEC_AT_PROBE=second value")) return 102;
#ifdef EXEC_WITH_PATH
    if (!environ[3] || strcmp(environ[3], "PATH=absent:junk::/cap") || environ[4]) return 122;
#else
    if (environ[3]) return 122;
#endif
    char byte = 0;
    if (read(0, &byte, 1) != -1 || errno != EBADF) return 97;
    if (write(51, "X", 1) != -1 || errno != EBADF) return 98;
    if (close(3) != -1 || errno != EBADF) return 108;
    if (close(PROCESS_CWD) != -1 || errno != EBADF) return 109;
#ifdef EXEC_WITH_LIBC_CWD
    int input = open("input", O_RDONLY);
    if (input < 0) return 110;
#else
    __wasi_fd_t input;
    if (__wasi_path_open(PROCESS_CWD, 0, "input", 0, __WASI_RIGHTS_FD_READ, 0, 0, &input)) return 110;
#endif
    if (read(input, &byte, 1) != 1 || byte != 'R' || close(input)) return 111;
    if (write(50, "R\n", 2) != 2) return 99;
    return 127;
}
