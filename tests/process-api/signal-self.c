#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <unistd.h>

static volatile sig_atomic_t handled;

static void handler(int number) {
    if (number == SIGUSR1) handled++;
}

int main(void) {
    pid_t self = getpid();
    struct sigaction action = {.sa_handler = handler};
    sigset_t mask, pending, original;
    if (self <= 0 || sigemptyset(&action.sa_mask) || sigaction(SIGUSR1, &action, NULL)) return 90;
    if (kill(self, SIGUSR1) || handled != 1) {
        fprintf(stderr, "self SIGUSR1: errno=%d delivered=%d\n", errno, (int)handled);
        return 91;
    }
    if (sigemptyset(&mask) || sigaddset(&mask, SIGUSR1) || sigprocmask(SIG_BLOCK, &mask, &original)) return 92;
    if (kill(self, SIGUSR1) || handled != 1 || sigpending(&pending) || sigismember(&pending, SIGUSR1) != 1) return 93;
    if (sigprocmask(SIG_SETMASK, &original, NULL) || handled != 2) return 94;
    action.sa_handler = SIG_IGN;
    if (sigaction(SIGUSR1, &action, NULL) || kill(self, SIGUSR1) || handled != 2) return 95;
    return puts("process-signal-self-ok") < 0;
}
