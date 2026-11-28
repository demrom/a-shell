// SPDX-License-Identifier: 0BSD
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <stdio.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static volatile int server_state;

int main(void) {
    enum { count = 2 };
    int request[count][2], reply[count][2];
    pid_t child[count];
    for (int i = 0; i < count; ++i) {
        if (pipe(request[i]) || pipe(reply[i])) return 89;
    }
    server_state = 12;
    for (int i = 0; i < count; ++i) {
        child[i] = fork();
        if (child[i] < 0) {
            fprintf(stderr, "process-fork-server: fork %d errno=%d\n", i, errno);
            return 90;
        }
        if (!child[i]) {
            for (int j = 0; j < count; ++j) {
                if (close(request[j][1]) || close(reply[j][0])) _exit(91);
                if (j != i && (close(request[j][0]) || close(reply[j][1]))) _exit(91);
            }
            char byte;
            if (server_state != 12 || read(request[i][0], &byte, 1) != 1) _exit(92);
            server_state += i;
            byte += server_state;
            if (write(reply[i][1], &byte, 1) != 1) _exit(93);
            _exit(3 + i);
        }
    }
    // Neither child can complete before the parent has returned twice from fork.
    for (int i = 0; i < count; ++i) {
        if (close(request[i][0]) || close(reply[i][1])) return 94;
        char byte = 'A' + i;
        if (write(request[i][1], &byte, 1) != 1 || close(request[i][1])) return 95;
    }
    const struct timespec delay = {0, 10000000};
    for (int i = 0; i < count; ++i) {
        int status = -1;
        pid_t observed = 0;
        for (unsigned int tries = 0; tries < 300 && !observed; ++tries) {
            observed = waitpid(child[i], &status, WNOHANG);
            if (observed < 0 && errno == EINTR) observed = 0;
            if (!observed) nanosleep(&delay, NULL);
        }
        if (observed != child[i] || !WIFEXITED(status) || WEXITSTATUS(status) != 3 + i) return 96;
        char byte;
        if (read(reply[i][0], &byte, 1) != 1 || byte != (i == 0 ? 'M' : 'O') || close(reply[i][0])) return 97;
    }
    if (server_state != 12) return 98;
    return puts("process-fork-server-ok") < 0;
}
