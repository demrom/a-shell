// A duplicated WebView file must use the host open description's offset.
#include <stdint.h>
#include <unistd.h>
#include <wasi/api.h>

__attribute__((import_module("ashell_v1"), import_name("process_dup2")))
extern int duplicate(int source, int target);

int main(void) {
    const __wasi_rights_t rights = __WASI_RIGHTS_FD_READ | __WASI_RIGHTS_FD_WRITE |
        __WASI_RIGHTS_FD_SEEK | __WASI_RIGHTS_FD_TELL;
    __wasi_fd_t file;
    if (__wasi_path_open(3, __WASI_LOOKUPFLAGS_SYMLINK_FOLLOW, "fixture", 0,
                         rights, 0, 0, &file)) return 90;
    if (duplicate(file, 50)) return 91;
    uint8_t byte;
    if (read(file, &byte, 1) != 1 || byte != 'R') return 92;
    if (read(50, &byte, 1) != 1 || byte != 'S') return 93;
    __wasi_size_t moved;
    __wasi_iovec_t input = {&byte, 1};
    if (__wasi_fd_pread(file, &input, 1, 0, &moved) || moved != 1 || byte != 'R') return 94;
    __wasi_filesize_t offset;
    if (__wasi_fd_tell(50, &offset) || offset != 2) return 95;
    const uint8_t marker = 'X';
    const __wasi_ciovec_t output = {&marker, 1};
    if (__wasi_fd_pwrite(file, &output, 1, 0, &moved) || moved != 1) return 96;
    if (write(50, "T", 1) != 1 || __wasi_fd_tell(file, &offset) || offset != 3) return 97;
    const __wasi_filedelta_t large = INT64_C(9007199254740993);
    if (__wasi_fd_seek(file, large, __WASI_WHENCE_SET, &offset) || offset != large ||
        __wasi_fd_tell(50, &offset) || offset != large) return 98;
    if (__wasi_fd_seek(50, 0, __WASI_WHENCE_SET, &offset) || offset ||
        read(file, &byte, 1) != 1 || byte != 'X') return 99;
    if (close(file) || close(50) || close(3) || close(4)) return 100;
    static const char message[] = "process-webview-native-offset-ok\n";
    return write(1, message, sizeof(message) - 1) == sizeof(message) - 1 ? 0 : 101;
}
