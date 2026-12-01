// SPDX-License-Identifier: 0BSD
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc != 2 || (strcmp(argv[1], "read") && strcmp(argv[1], "write"))) return 80;
    int writable = !strcmp(argv[1], "write");
    pid_t child = fork();
    if (child < 0) { perror("fork"); return 81; }
    if (!child) {
        int fd = open("probe-input", writable ? O_WRONLY : O_RDONLY);
        if (fd < 0 || dup2(fd, STDIN_FILENO) < 0 || (fd != STDIN_FILENO && close(fd))) {
            perror("redirect");
            _exit(82);
        }
        char *args[] = {"dash", "-c", writable ?
            "if read -r line; then exit 83; fi; printf 'native-write-stdin-ok\\n'" :
            "read -r line && test \"$line\" = C && printf 'native-read-stdin-ok\\n'", NULL};
        execvp(args[0], args);
        fprintf(stderr, "native stdin execvp: errno=%d\n", errno);
        _exit(84);
    }
    int status;
    pid_t waited;
    do { waited = waitpid(child, &status, 0); } while (waited < 0 && errno == EINTR);
    if (waited != child || !WIFEXITED(status)) { perror("waitpid"); return 85; }
    return WEXITSTATUS(status);
}
