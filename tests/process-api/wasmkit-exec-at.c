// Exercise the descriptor-relative WasmKit image switch, not libc execve or fork.
#include <stdint.h>
#include <unistd.h>
#include <wasi/api.h>

struct text { const char *bytes; uint32_t length; };
#define TEXT(value) {value, sizeof(value) - 1}
#define PROCESS_CWD INT32_MAX

__attribute__((import_module("ashell_v1"), import_name("process_chdir_at")))
extern int chdir_at(uint32_t dir, const char *path, uint32_t length);

__attribute__((import_module("ashell_v1"), import_name("process_exec_at")))
extern int exec_at(uint32_t dir, const char *path, uint32_t length,
                   const struct text *argv, uint32_t argc, const struct text *envp, uint32_t envc);
__attribute__((import_module("ashell_v1"), import_name("process_dup2")))
extern int duplicate(int source, int target);
__attribute__((import_module("ashell_v1"), import_name("process_fd_flags")))
extern int flags(int fd, int action);

int main(void) {
    const struct text args[] = {TEXT("literal 'argv[0]'"), TEXT(""), TEXT("space \"quoted\"")};
    const struct text vars[] = {TEXT("EXEC_AT_PROBE=explicit value"), TEXT("EXEC_AT_ORDER="), TEXT("EXEC_AT_PROBE=second value")};
    if (duplicate(1, 50) || duplicate(1, 51) || flags(51, 1) || close(0)) return 90;
    if (exec_at(3, "absent", 6, args, 3, vars, 3) != -__WASI_ERRNO_NOENT) return 91;
    if (exec_at(3, "junk", 4, args, 3, vars, 3) != -__WASI_ERRNO_NOEXEC) return 92;
    if (exec_at(3, "no-entry", 8, args, 3, vars, 3) != -__WASI_ERRNO_NOEXEC) return 100;
    if (exec_at(3, "no-exec-mode", 12, args, 3, vars, 3) != -__WASI_ERRNO_ACCES) return 101;
    if (write(51, "E", 1) != 1) return 93; // Failed exec must not close CLOEXEC slots in the old image.
    if (chdir_at(3, ".", 1) != 0) return 103;
    if (chdir_at(PROCESS_CWD, "absent", 6) != -__WASI_ERRNO_NOENT) return 104;
    if (chdir_at(PROCESS_CWD, "..", 2) != -__WASI_ERRNO_PERM) return 105;
    if (chdir_at(PROCESS_CWD, "", 0) != -__WASI_ERRNO_NOENT) return 106;
    if (flags(3, 1)) return 107;
    (void)exec_at(PROCESS_CWD, "replacement", 11, args, 3, vars, 3);
    return 94; // Successful replacement must never return here.
}
