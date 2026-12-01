#include <ashell/process.h>
#include <errno.h>
#include <stddef.h>
#include <termios.h>
#include <unistd.h>
#include <wasi/api.h>

_Static_assert(sizeof(struct termios) == 44 && offsetof(struct termios, c_ispeed) == 36,
               "ashell_v1 termios wire layout");

static int tty(int operation, int fd, int value, struct termios *attrs) {
    int32_t result = ashell_process_tty(operation, fd, value, attrs);
    if (result >= 0) return result;
    errno = -result;
    return -1;
}

int tcgetattr(int fd, struct termios *attrs) {
    if (!attrs) { errno = EFAULT; return -1; }
    return tty(ASHELL_TTY_GETATTR, fd, 0, attrs);
}

int tcsetattr(int fd, int action, const struct termios *attrs) {
    if (action < TCSANOW || action > TCSAFLUSH) { errno = EINVAL; return -1; }
    if (!attrs) { errno = EFAULT; return -1; }
    struct termios input = *attrs;
    return tty(ASHELL_TTY_SETATTR, fd, action, &input);
}

int isatty(int fd) {
    struct termios attributes;
    if (tcgetattr(fd, &attributes) == 0) return 1;
    // Older hosts do not provide terminal control. Retain WASI's device
    // fallback there, but never mistake a redirected host stream for a TTY.
    if (errno != ENOTSUP && errno != ENOSYS) return 0;
    __wasi_fdstat_t stat;
    __wasi_errno_t error = __wasi_fd_fdstat_get(fd, &stat);
    if (!error && stat.fs_filetype == __WASI_FILETYPE_CHARACTER_DEVICE) return 1;
    errno = error ? error : ENOTTY;
    return 0;
}

pid_t tcgetpgrp(int fd) { return tty(ASHELL_TTY_GETPGRP, fd, 0, NULL); }
int tcsetpgrp(int fd, pid_t group) { return tty(ASHELL_TTY_SETPGRP, fd, group, NULL); }
