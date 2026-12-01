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

#ifdef HERDR_ASHELL_COMMAND
extern FILE *ios_stdin(void);
extern FILE *ios_stdout(void);
#endif

static volatile sig_atomic_t resized, interrupted;

static void record_event(int number) {
    if (number == SIGWINCH) resized = 1;
    if (number == SIGINT) interrupted = 1;
}

static int print_size(int input, FILE *output, const char *event) {
    struct winsize size;
    if (ioctl(input, TIOCGWINSZ, &size)) return -1;
    return fprintf(output, "%s %u %u\n", event, (unsigned)size.ws_col, (unsigned)size.ws_row) < 0 ? -1 : 0;
}

static int run_witness(int input, FILE *output) {
    struct termios terminal;
    if (input < 0 || input >= FD_SETSIZE || tcgetattr(input, &terminal)) return 81;
    if (!(terminal.c_lflag & ISIG) || !(terminal.c_lflag & ICANON) || terminal.c_cc[VINTR] != 3) {
        fprintf(output, "TTY flags ISIG=%d ICANON=%d VINTR=%u\n", !!(terminal.c_lflag & ISIG),
                !!(terminal.c_lflag & ICANON), (unsigned)terminal.c_cc[VINTR]);
        fflush(output);
        return 82;
    }
    pid_t session = getsid(0), group = getpgrp(), foreground = tcgetpgrp(input);
    int tty = open("/dev/tty", O_RDONLY);
    if (tty < 0 || session < 1 || foreground != group || tcgetpgrp(tty) != foreground) return 83;
    if (close(tty)) return 84;
    struct sigaction action = {.sa_handler = record_event};
    sigset_t events, waiting;
    if (sigemptyset(&action.sa_mask) || sigemptyset(&events) || sigaddset(&events, SIGINT) ||
        sigaddset(&events, SIGWINCH) || sigprocmask(SIG_BLOCK, &events, &waiting) ||
        sigdelset(&waiting, SIGINT) || sigdelset(&waiting, SIGWINCH) ||
        sigaction(SIGINT, &action, NULL) || sigaction(SIGWINCH, &action, NULL)) return 85;
    if (fprintf(output, "READY sid=%ld pgid=%ld foreground=%ld\n", (long)session, (long)group, (long)foreground) < 0 ||
        print_size(input, output, "SIZE") || fflush(output)) return 86;
    for (;;) {
        if (resized) {
            resized = 0;
            if (print_size(input, output, "WINCH") || fflush(output)) return 87;
        }
        if (interrupted) {
            interrupted = 0;
            if (fputs("INT\n", output) == EOF || fflush(output)) return 87;
        }
        // Atomically unmask while waiting so a signal just before input cannot be lost.
        fd_set readable;
        FD_ZERO(&readable);
        FD_SET(input, &readable);
        if (pselect(input + 1, &readable, NULL, NULL, NULL, &waiting) < 0) {
            if (errno == EINTR) continue;
            return 88;
        }
        unsigned char byte;
        ssize_t n = read(input, &byte, 1);
        if (n < 0) {
            if (errno == EINTR) continue;
            return 88;
        }
        if (!n) return fputs("EOF\n", output) == EOF || fflush(output) ? 89 : 0;
        if (byte == '0' || byte == '1') {
            if (byte == '0') terminal.c_lflag &= ~ISIG;
            else terminal.c_lflag |= ISIG;
            if (tcsetattr(input, TCSANOW, &terminal) || fprintf(output, "ISIG %c\n", byte) < 0) return 90;
        } else if (byte != '\n' && fprintf(output, "BYTE %u\n", (unsigned)byte) < 0) return 90;
        if (fflush(output)) return 90;
    }
}

#ifdef HERDR_ASHELL_COMMAND
int herdr_tty_witness_main(int argc, char **argv) {
    (void)argc;
    (void)argv;
    return run_witness(fileno(ios_stdin()), ios_stdout());
}
#else
int main(void) { return run_witness(STDIN_FILENO, stdout); }
#endif
