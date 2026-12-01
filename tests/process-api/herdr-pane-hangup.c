// SPDX-License-Identifier: 0BSD
#include <fcntl.h>
#include <signal.h>
#include <unistd.h>
#include <sys/select.h>
#include <termios.h>
#include <stdio.h>

extern FILE *ios_stdin(void);
static int receipt;
static volatile sig_atomic_t saw_hup;
static void handler(int signal) {
    (void)signal;
    saw_hup = 1;
    (void)write(receipt, "HUP\n", 4);
}
int herdr_pane_hangup_main(int argc, char **argv) {
    if (argc != 2) return 80;
    int input = fileno(ios_stdin());
    struct termios state;
    if (tcgetattr(input, &state)) return 81;
    receipt = open(argv[1], O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (receipt < 0) return 82;
    struct sigaction action = {.sa_handler = handler};
    sigemptyset(&action.sa_mask);
    if (sigaction(SIGHUP, &action, NULL)) return 83;
    sigset_t mask;
    if (sigprocmask(SIG_SETMASK, NULL, &mask)) return 84;
    if (dprintf(receipt, "READY inherited_block=%d\n", sigismember(&mask, SIGHUP)) < 0) return 84;
    for (int i = 0; i < 20 && !saw_hup; ++i) {
        struct timespec timeout = {.tv_sec = 1};
        (void)pselect(0, NULL, NULL, NULL, &timeout, NULL);
    }
    close(receipt);
    return saw_hup ? 0 : 85;
}
