#include <ashell/process.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>

int main(void) {
    /* The worker's admitted directory was renamed and the old name replaced. */
    if (ashell_process_has_cwd() != 1) return 90;
    int fd = open("input", O_RDONLY);
    if (fd < 0) return 91;
    char byte = 0;
    if (read(fd, &byte, 1) != 1 || close(fd) != 0 || byte != 'R') return 91;
    /* The cwd is private, not an inherited guest descriptor. */
    errno = 0;
    if (close(3) != -1 || errno != EBADF) return 92;
    return write(STDOUT_FILENO, &byte, 1) == 1 ? 0 : 93;
}
