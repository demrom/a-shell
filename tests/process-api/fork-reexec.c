// SPDX-License-Identifier: 0BSD
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#define REPORT_FD 50
#define CLOEXEC_FD 51
#define CHILD_DIRECTORY "reexec-child"
#define CWD_WITNESS "cwd-witness"
#define IMAGE "./fork-reexec-image"
#define MISSING "./fork-reexec-missing"
#define ARGV0 "custom 'argv zero'"
#define ARG1 "spaces \"and quotes\""

#ifdef PROCESS_REEXEC_IMAGE
int main(int argc, char **argv) {
    if (argc != 4 || strcmp(argv[0], ARGV0) || strcmp(argv[1], ARG1) || argv[2][0] || argv[3][0] == '\0')
        return 96;
    char *end = NULL;
    long pid = strtol(argv[3], &end, 10);
    if (*end || pid != (long)getpid()) return 97;
    const char *value = getenv("ASHELL_REEXEC_CHILD");
    if (!value || strcmp(value, "explicit 'environment'") || getenv("ASHELL_REEXEC_PARENT")) return 98;
    if (fcntl(CLOEXEC_FD, F_GETFD) != -1 || errno != EBADF) return 99;
    char witness;
    int fd = open(CWD_WITNESS, O_RDONLY);
    if (fd < 0 || read(fd, &witness, 1) != 1 || witness != 'C' || close(fd)) return 105;
    // An ordinary status 127 is only a success when the new image also writes R.
    return write(REPORT_FD, "R", 1) == 1 ? 127 : 100;
}
#else
static int child_exec(int read_fd, int write_fd) {
    if (close(read_fd) || dup2(write_fd, REPORT_FD) != REPORT_FD ||
        dup2(write_fd, CLOEXEC_FD) != CLOEXEC_FD || close(write_fd) ||
        fcntl(CLOEXEC_FD, F_SETFD, FD_CLOEXEC) || chdir(CHILD_DIRECTORY)) return 91;
    char pid[32];
    if (snprintf(pid, sizeof(pid), "%ld", (long)getpid()) <= 0) return 92;
    char *args[] = {ARGV0, ARG1, "", pid, NULL};
    char *environment[] = {"ASHELL_REEXEC_CHILD=explicit 'environment'", NULL};
    if (execve(MISSING, args, environment) != -1 || errno != ENOENT) return 93;
    int witness = open(CWD_WITNESS, O_CREAT | O_EXCL | O_WRONLY, 0600);
    if (witness < 0 || write(witness, "C", 1) != 1 || close(witness)) return 106;
    if (write(REPORT_FD, "E", 1) != 1) return 94;
    execve(IMAGE, args, environment);
    return 95;
}

int main(void) {
    int report[2];
    if (setenv("ASHELL_REEXEC_PARENT", "not-in-envp", 1) || pipe(report)) return 89;
    if (report[0] == REPORT_FD || report[1] == REPORT_FD || report[0] == CLOEXEC_FD || report[1] == CLOEXEC_FD)
        return 89;
    pid_t child = fork();
    if (child < 0) {
        int error = errno;
        fprintf(stderr, "process-fork-reexec: fork errno=%d\n", error);
        return 90;
    }
    if (!child) _exit(child_exec(report[0], report[1]));
    if (close(report[1])) return 101;
    char bytes[3] = {0};
    size_t count = 0;
    ssize_t got = 0;
    while (count < sizeof(bytes)) {
        got = read(report[0], bytes + count, sizeof(bytes) - count);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) break;
        count += (size_t)got;
    }
    if (close(report[0])) return 102;
    int status = -1;
    pid_t observed;
    do { observed = waitpid(child, &status, 0); } while (observed < 0 && errno == EINTR);
    if (got || count != 2 || memcmp(bytes, "ER", 2) || observed != child ||
        !WIFEXITED(status) || WEXITSTATUS(status) != 127) {
        fprintf(stderr, "process-fork-reexec: child=%ld bytes=%zu first=%d second=%d wait=%ld status=%d\n",
                (long)child, count, (unsigned char)bytes[0], (unsigned char)bytes[1], (long)observed, status);
        return 103;
    }
    if (waitpid(child, NULL, WNOHANG) != -1 || errno != ECHILD) return 104;
    if (access(CWD_WITNESS, F_OK) != -1 || errno != ENOENT ||
        access(CHILD_DIRECTORY "/" CWD_WITNESS, F_OK)) return 107;
    return puts("process-fork-reexec-ok") < 0;
}
#endif
