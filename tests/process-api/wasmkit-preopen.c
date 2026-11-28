// SPDX-License-Identifier: 0BSD
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <wasi/api.h>

int main(void) {
    __wasi_prestat_t preopen;
#ifdef EXPECT_NO_PREOPEN
    if (__wasi_fd_prestat_get(3, &preopen) != __WASI_ERRNO_BADF) return 85;
    return puts("process-wasmkit-empty-preopens-ok") < 0;
#else
    char path[3];
    __wasi_fd_t input;
    if (__wasi_fd_prestat_get(3, &preopen) || preopen.tag != __WASI_PREOPENTYPE_DIR ||
        preopen.u.dir.pr_name_len != sizeof(path)) return 80;
    if (__wasi_fd_prestat_dir_name(3, (uint8_t *)path, sizeof(path)) || memcmp(path, "cap", 3)) return 81;
    if (__wasi_path_open(3, 0, "input", 0, __WASI_RIGHTS_FD_READ, 0, 0, &input)) return 82;
    char received = 0;
    if (read(input, &received, 1) != 1 || received != 'R') return 83;
    if (close(input)) return 84;
    return puts("process-wasmkit-rename-preopen-ok") < 0;
#endif
}
