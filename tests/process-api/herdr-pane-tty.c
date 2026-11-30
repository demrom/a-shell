// SPDX-License-Identifier: 0BSD
#define _POSIX_C_SOURCE 200809L
#define _DARWIN_C_SOURCE 1
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <sys/ioctl.h>
#include <sys/select.h>
#include <termios.h>
#include <unistd.h>

static volatile sig_atomic_t resized, interrupted;

static void record_event(int number) {
    if (number == SIGWINCH) resized = 1;
    if (number == SIGINT) interrupted = 1;
}

static int print_size(const char *event) {
    struct winsize size;
    if (ioctl(STDIN_FILENO, TIOCGWINSZ, &size)) return -1;
    return printf("%s %u %u\n", event, (unsigned)size.ws_col, (unsigned)size.ws_row) < 0 ? -1 : 0;
}

int main(void) {
    struct termios terminal;
    if (setvbuf(stdout, NULL, _IONBF, 0) || tcgetattr(STDIN_FILENO, &terminal)) return 81;
    if (!(terminal.c_lflag & ISIG) || !(terminal.c_lflag & ICANON) || terminal.c_cc[VINTR] != 3) return 82;
    pid_t session = getsid(0), group = getpgrp(), foreground = tcgetpgrp(STDIN_FILENO);
    int tty = open("/dev/tty", O_RDONLY);
    if (tty < 0 || session < 1 || foreground != group || tcgetpgrp(tty) != foreground) return 83;
    if (close(tty)) return 84;
    struct sigaction action = {.sa_handler = record_event};
    sigset_t events, waiting;
    if (sigemptyset(&action.sa_mask) || sigemptyset(&events) || sigaddset(&events, SIGINT) ||
        sigaddset(&events, SIGWINCH) || sigprocmask(SIG_BLOCK, &events, &waiting) ||
        sigdelset(&waiting, SIGINT) || sigdelset(&waiting, SIGWINCH) ||
        sigaction(SIGINT, &action, NULL) || sigaction(SIGWINCH, &action, NULL)) return 85;
    if (printf("READY sid=%ld pgid=%ld foreground=%ld\n", (long)session, (long)group, (long)foreground) < 0 ||
        print_size("SIZE")) return 86;
    for (;;) {
        if (resized) {
            resized = 0;
            if (print_size("WINCH")) return 87;
        }
        if (interrupted) {
            interrupted = 0;
            if (puts("INT") == EOF) return 87;
        }
        // Atomically unmask while waiting so a signal just before input cannot be lost.
        fd_set input;
        FD_ZERO(&input);
        FD_SET(STDIN_FILENO, &input);
        if (pselect(STDIN_FILENO + 1, &input, NULL, NULL, NULL, &waiting) < 0) {
            if (errno == EINTR) continue;
            return 88;
        }
        unsigned char byte;
        ssize_t n = read(STDIN_FILENO, &byte, 1);
        if (n < 0) {
            if (errno == EINTR) continue;
            return 88;
        }
        if (!n) return puts("EOF") == EOF ? 89 : 0;
        if (byte == '0' || byte == '1') {
            if (byte == '0') terminal.c_lflag &= ~ISIG;
            else terminal.c_lflag |= ISIG;
            if (tcsetattr(STDIN_FILENO, TCSANOW, &terminal) || printf("ISIG %c\n", byte) < 0) return 90;
        } else if (byte != '\n' && printf("BYTE %u\n", (unsigned)byte) < 0) return 90;
    }
}
