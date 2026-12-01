#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>

int main(int argc, char **argv) {
    struct termios original, changed, observed;
    if (tcgetattr(-1, &original) != -1 || errno != EBADF) return 1;
    if (tcgetpgrp(-1) != -1 || errno != EBADF) return 2;
    char name[sizeof("/dev/tty")];
    if (ttyname_r(-1, name, sizeof(name)) != EBADF) return 14;
    errno = 0;
    if (ttyname(-1) != NULL || errno != EBADF) return 15;
    if (tcflush(-1, TCIFLUSH) != -1 || errno != EBADF ||
        tcdrain(-1) != -1 || errno != EBADF ||
        tcflow(-1, TCOOFF) != -1 || errno != EBADF ||
        tcsendbreak(-1, 0) != -1 || errno != EBADF) return 25;
    if (argc == 2 && !strcmp(argv[1], "-")) {
        int result = tcgetattr(STDIN_FILENO, &original);
        if (result != -1 || errno != ENOTTY) {
            fprintf(stderr, "tcgetattr on redirected stdin: result=%d errno=%d\n", result, errno);
            return 3;
        }
        result = tcgetpgrp(STDIN_FILENO);
        if (result != -1 || errno != ENOTTY) {
            fprintf(stderr, "tcgetpgrp on redirected stdin: result=%d errno=%d\n", result, errno);
            return 4;
        }
        if (ttyname_r(STDIN_FILENO, name, sizeof(name)) != ENOTTY) return 16;
        errno = 0;
        if (ttyname(STDIN_FILENO) != NULL || errno != ENOTTY) return 17;
        if (tcflush(STDIN_FILENO, TCIOFLUSH) != -1 || errno != ENOTTY ||
            tcdrain(STDIN_FILENO) != -1 || errno != ENOTTY ||
            tcflow(STDIN_FILENO, TCION) != -1 || errno != ENOTTY ||
            tcsendbreak(STDIN_FILENO, 0) != -1 || errno != ENOTTY) return 26;
        puts("process-tty-redirect-ok");
        return 0;
    }
    int local = argc == 2 && !strcmp(argv[1], "local");
    if (!local && argc != 3) return 5;
    pid_t shell = local ? getpgrp() : atoi(argv[1]), child = local ? shell : atoi(argv[2]);
    if (shell <= 0 || child <= 0) return 13;
    if (tcgetpgrp(STDIN_FILENO) != shell) return 6;
    if (tcsetpgrp(STDIN_FILENO, 999) != -1 || errno != EPERM) return 12;
    if (tcsetpgrp(STDIN_FILENO, child) != 0) return 7;
    pid_t foreground = tcgetpgrp(STDOUT_FILENO);
    if (tcsetpgrp(STDIN_FILENO, shell) != 0 || foreground != child) return 8;
    if (tcgetattr(STDIN_FILENO, &original) != 0) return 9;
    changed = original;
    changed.c_lflag ^= ECHO;
    if (cfsetispeed(&changed, B0) != 0 || cfgetispeed(&changed) != 0) return 21;
    if (cfsetispeed(&changed, B9600) != 0 || cfsetospeed(&changed, B38400) != 0) return 22;
    if (cfsetospeed(&changed, UINT32_MAX) != -1 || errno != EINVAL) return 23;
    if (tcsetattr(STDIN_FILENO, TCSANOW, &changed) != 0) return 10;
    int status = tcgetattr(STDOUT_FILENO, &observed);
    if (tcsetattr(STDIN_FILENO, TCSANOW, &original) != 0 || status != 0 ||
        observed.c_lflag != changed.c_lflag) return 11;
    if (cfgetispeed(&observed) != 9600 || cfgetospeed(&observed) != 38400) return 24;
    if (ttyname_r(STDIN_FILENO, name, sizeof(name) - 1) != ERANGE) return 18;
    if (ttyname_r(STDIN_FILENO, name, sizeof(name)) || strcmp(name, "/dev/tty")) return 19;
    const char *alias = ttyname(STDOUT_FILENO);
    if (!alias || strcmp(alias, name)) return 20;
    if (tcflush(STDIN_FILENO, -1) != -1 || errno != EINVAL ||
        tcflow(STDIN_FILENO, -1) != -1 || errno != EINVAL) return 27;
    if (tcflush(STDIN_FILENO, TCIFLUSH) != -1 || errno != ENOTSUP ||
        tcflush(STDIN_FILENO, TCOFLUSH) != -1 || errno != ENOTSUP ||
        tcflush(STDIN_FILENO, TCIOFLUSH) != -1 || errno != ENOTSUP ||
        tcdrain(STDOUT_FILENO) != -1 || errno != ENOTSUP ||
        tcflow(STDOUT_FILENO, TCOOFF) != -1 || errno != ENOTSUP ||
        tcflow(STDOUT_FILENO, TCOON) != -1 || errno != ENOTSUP) return 28;
    if (tcflow(STDIN_FILENO, TCIOFF) != 0 || tcflow(STDIN_FILENO, TCION) != 0 ||
        tcsendbreak(STDOUT_FILENO, 0) != 0 || tcsendbreak(STDOUT_FILENO, 1) != 0) return 29;
    puts("process-tty-ok");
    return 0;
}
