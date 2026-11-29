// SPDX-License-Identifier: 0BSD
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int result(int status) {
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return 125;
}

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    int hup = !strcmp(argv[1], "--send-hup");
    if (hup && argc < 3) return 2;
    int hold[2], ready[2];
    if (hup && (pipe(hold) || pipe(ready))) return 124;
    char **command = argv + 1 + hup;
    pid_t child = fork();
    if (child == 0) {
        if (hup && (close(hold[1]) || close(ready[0]) ||
                    dup2(hold[0], STDIN_FILENO) < 0 || dup2(ready[1], STDOUT_FILENO) < 0 ||
                    close(hold[0]) || close(ready[1]))) _Exit(124);
        execvp(command[0], command);
        fprintf(stderr, "run-on-worker: %s: exec errno=%d\n", command[0], errno);
        _Exit(126);
    }
    int status;
    if (child > 0 && hup) {
        close(hold[0]);
        close(ready[1]);
        char marker;
        if (read(ready[0], &marker, 1) != 1 || marker != 'R' || kill(child, SIGHUP)) return 124;
        const struct timespec pause = {.tv_nsec = 10000000};
        for (int i = 0; i < 30; ++i) {
            pid_t observed = waitpid(child, &status, WNOHANG);
            if (observed == child) return result(status);
            if (observed < 0 && errno != EINTR) return 125;
            nanosleep(&pause, NULL);
        }
        if (write(hold[1], "go\n", 3) != 3 || close(hold[1])) return 124;
        char output[256];
        ssize_t count;
        while ((count = read(ready[0], output, sizeof(output))) > 0)
            if (fwrite(output, 1, (size_t)count, stdout) != (size_t)count) return 124;
        if (count < 0 || close(ready[0])) return 124;
    }
    if (child < 0 || waitpid(child, &status, 0) != child) {
        fprintf(stderr, "run-on-worker: fork/wait errno=%d\n", errno);
        return 125;
    }
    return result(status);
}
