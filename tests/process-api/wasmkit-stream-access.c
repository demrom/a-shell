#include <errno.h>
#include <unistd.h>

int main(void) {
    char byte = 0;
    /* Both guest descriptors borrow the same full-duplex native description. */
    if (read(STDIN_FILENO, &byte, 1) != 1 || byte != 'R') return 90;
    errno = 0;
    if (write(STDIN_FILENO, "X", 1) != -1 || errno != EBADF) return 91;
    errno = 0;
    if (read(STDOUT_FILENO, &byte, 1) != -1 || errno != EBADF) return 92;
    return write(STDOUT_FILENO, "W", 1) == 1 ? 0 : 93;
}
