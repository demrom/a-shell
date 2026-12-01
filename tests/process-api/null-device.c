#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/wait.h>
#include <unistd.h>

static int check_mode(int mode) {
    int fd = open("/dev/null", mode);
    if (fd < 0) {
        fprintf(stderr, "open /dev/null mode=%d errno=%d\n", mode, errno);
        return 1;
    }
    char byte = 'N';
    errno = 0;
    ssize_t read_count = read(fd, &byte, 1);
    int read_error = errno;
    errno = 0;
    ssize_t write_count = write(fd, &byte, 1);
    int write_error = errno;
    ssize_t after_write = mode == O_RDWR ? read(fd, &byte, 1) : 0;
    if (close(fd) != 0 || after_write != 0 ||
        (mode == O_WRONLY ? read_count != -1 || read_error != EBADF : read_count != 0) ||
        (mode == O_RDONLY ? write_count != -1 || write_error != EBADF : write_count != 1) ||
        byte != 'N') {
        fprintf(stderr, "null mode=%d read=%zd/%d write=%zd/%d\n",
                mode, read_count, read_error, write_count, write_error);
        return 1;
    }
    return 0;
}

int main(void) {
    pid_t child = fork();
    if (child < 0) {
        perror("fork");
        return 1;
    }
    if (child == 0)
        _exit(check_mode(O_RDONLY) || check_mode(O_WRONLY) || check_mode(O_RDWR));
    int status;
    if (waitpid(child, &status, 0) != child || !WIFEXITED(status) || WEXITSTATUS(status) != 0)
        return 1;
    puts("process-null-device-ok");
    return 0;
}
