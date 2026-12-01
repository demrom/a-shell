#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/wait.h>
#include <unistd.h>

int main(void) {
    int fd = open("/dev/null", O_RDWR);
    if (fd <= STDIN_FILENO || close(fd) != 0) return 90;
    pid_t child = fork();
    if (child < 0) return 91;
    if (child == 0) {
        if (close(STDIN_FILENO) != 0) _exit(92);
        errno = 0;
        fd = open("/dev/null", O_RDWR | O_NOCTTY);
        if (fd != STDIN_FILENO) {
            fprintf(stderr, "open after close(stdin): fd=%d errno=%d\n", fd, errno);
            _exit(93);
        }
        char byte;
        _exit(read(fd, &byte, 1) != 0 || write(fd, "x", 1) != 1 ? 94 : 17);
    }
    int status;
    if (waitpid(child, &status, 0) != child) return 95;
    if (!WIFEXITED(status)) return 96;
    if (WEXITSTATUS(status) != 17) return WEXITSTATUS(status);
    if (fcntl(STDIN_FILENO, F_GETFD) < 0) return 97;
    return puts("process-open-null-ok") < 0;
}
