#include <errno.h>
#include <unistd.h>
#include <wasi/api.h>

int main(void) {
    __wasi_prestat_t preopen;
    if (__wasi_fd_prestat_get(3, &preopen) != __WASI_ERRNO_BADF) return 90;
    errno = 0;
    if (close(STDIN_FILENO) != -1 || errno != EBADF) return 91;
    errno = 0;
    if (close(STDERR_FILENO) != -1 || errno != EBADF) return 92;
#ifdef EXACT_EMPTY
    errno = 0;
    if (close(STDOUT_FILENO) != -1 || errno != EBADF) return 93;
#else
    if (lseek(STDOUT_FILENO, 0, SEEK_CUR) != 1) return 94;
    if (write(STDOUT_FILENO, "A", 1) != 1 || lseek(50, 0, SEEK_CUR) != 2) return 95;
    if (close(STDOUT_FILENO) != 0 || write(50, "B", 1) != 1) return 96;
#endif
    return 0;
}
