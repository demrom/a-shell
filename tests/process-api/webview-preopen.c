// WebView capability lane: path arguments use an opened preopen, not its label.
#include <stdint.h>
#include <unistd.h>
#include <wasi/api.h>

int main(void) {
    __wasi_prestat_t preopen;
    uint8_t name[1];
    if (__wasi_fd_prestat_get(3, &preopen) || preopen.u.dir.pr_name_len != 1 ||
        __wasi_fd_prestat_dir_name(3, name, sizeof(name)) || name[0] != '.') return 90;
    __wasi_filestat_t info;
    if (__wasi_fd_filestat_get(3, &info) || info.filetype != __WASI_FILETYPE_DIRECTORY) return 91;
    if (__wasi_path_filestat_get(3, __WASI_LOOKUPFLAGS_SYMLINK_FOLLOW, "fixture", &info) ||
        info.size != 1 || info.filetype != __WASI_FILETYPE_REGULAR_FILE) return 92;
    __wasi_fd_t file;
    if (__wasi_path_open(3, __WASI_LOOKUPFLAGS_SYMLINK_FOLLOW, "fixture", 0,
                         __WASI_RIGHTS_FD_READ, 0, 0, &file)) return 93;
    char byte = 0;
    if (read(file, &byte, 1) != 1 || byte != 'R' || close(file)) return 94;
    if (__wasi_path_open(3, __WASI_LOOKUPFLAGS_SYMLINK_FOLLOW, "../outside", 0,
                         __WASI_RIGHTS_FD_READ, 0, 0, &file) != __WASI_ERRNO_NOTCAPABLE) return 95;
    if (__wasi_path_create_directory(3, "must-not-use-ambient") != __WASI_ERRNO_NOTSUP) return 96;
    if (close(3) || __wasi_path_open(3, 0, "fixture", 0,
                                    __WASI_RIGHTS_FD_READ, 0, 0, &file) != __WASI_ERRNO_BADF) return 97;
    if (close(4)) return 98;
    return write(1, "process-webview-preopen-ok\n", 27) == 27 ? 0 : 99;
}
