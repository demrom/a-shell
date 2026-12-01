#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <sys/wait.h>
#include <unistd.h>

static volatile sig_atomic_t child_event;

static void handle(int number) {
    if (number == SIGCHLD) child_event = 1;
}

int main(void) {
    struct sigaction action = {.sa_handler = handle};
    sigset_t blocked, original;
    if (sigemptyset(&action.sa_mask) || sigaction(SIGCHLD, &action, NULL) ||
        sigemptyset(&blocked) || sigaddset(&blocked, SIGCHLD) ||
        sigprocmask(SIG_BLOCK, &blocked, &original)) return 90;

    pid_t child = fork();
    if (child < 0) {
        fprintf(stderr, "fork errno=%d\n", errno);
        return 91;
    }
    if (child == 0) _exit(17);

    // A shell may suspend straight after fork and reap from its SIGCHLD handler.
    // No preparatory waitpid(WNOHANG) may be needed to enable delivery.
    int result = sigsuspend(&original);
    if (result != -1 || errno != EINTR || !child_event) {
        fprintf(stderr, "after fork: sigsuspend=%d errno=%d SIGCHLD=%d\n", result, errno, (int)child_event);
        return 92;
    }
    int status;
    if (waitpid(child, &status, WNOHANG) != child || !WIFEXITED(status) || WEXITSTATUS(status) != 17) return 93;
    if (sigprocmask(SIG_SETMASK, &original, NULL)) return 94;
    return puts("process-fork-sigchld-ok") < 0;
}
