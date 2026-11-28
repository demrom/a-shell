#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc != 3 || strcmp(argv[0], "literal 'argv[0]'") || argv[1][0] ||
        strcmp(argv[2], "space \"quoted\"")) return 95;
    const char *value = getenv("EXEC_AT_PROBE");
    if (!value || strcmp(value, "explicit value") || getenv("EXEC_AT_OLD")) return 96;
    char byte = 0;
    if (read(0, &byte, 1) != -1 || errno != EBADF) return 97;
    if (write(51, "X", 1) != -1 || errno != EBADF) return 98;
    if (write(50, "R\n", 2) != 2) return 99;
    return 127;
}
