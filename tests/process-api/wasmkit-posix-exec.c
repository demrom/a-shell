// Exercise libc execve/execvp, with cwd installed through the guest import.
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

__attribute__((import_module("ashell_v1"), import_name("process_chdir_at")))
extern int chdir_at(uint32_t dir, const char *path, uint32_t length);
__attribute__((import_module("ashell_v1"), import_name("process_fd_flags")))
extern int fd_flags(int fd, int action);
extern char **environ;

int main(void) {
    char *args[] = {"literal 'argv[0]'", "", "space \"quoted\"", NULL};
    char *vars[] = {"EXEC_AT_PROBE=explicit value", "EXEC_AT_ORDER=", "EXEC_AT_PROBE=second value", NULL};
    char *search[] = {vars[0], vars[1], vars[2], "PATH=absent:junk::/cap", NULL};
#ifdef EXEC_WITH_LIBC_CWD
    if (chdir("/cap") || chdir(".") || chdir("absent") != -1 || errno != ENOENT) return 123;
    int input = open("input", O_RDONLY);
    char byte;
    if (input < 0 || read(input, &byte, 1) != 1 || byte != 'R' || close(input)) return 124;
    // Until pinned mkdir is implemented it must not target the host cwd.
    if (mkdir("must-not-touch-host", 0700) != -1 || errno != ENOTSUP) return 125;
#else
    if (chdir_at(3, ".", 1)) return 123;
#endif
    if (dup2(1, 50) != 50 || dup2(1, 51) != 51 || fd_flags(51, 1) || close(0)) return 112;
    if (execve("absent", args, vars) != -1 || errno != ENOENT) return 113;
    if (execve("/cap/junk", args, vars) != -1 || errno != ENOEXEC) return 114;
    if (setenv("PATH", "/cap", 1)) return 115;
    if (execvp("./no-exec-mode", args) != -1 || errno != EACCES) return 116;
    environ = search;
    if (execvp("no-exec-mode", args) != -1 || errno != EACCES) return 117;
    if (execvp("missing-from-path", args) != -1 || errno != ENOENT) return 118;
    if (execve("", args, vars) != -1 || errno != ENOENT) return 119;
    if (fd_flags(3, 1) || write(51, "E", 1) != 1) return 120;
#ifdef EXEC_WITH_PATH
    // Empty PATH component selects the live cwd; earlier missing/non-directory
    // components do not stop search. Independent of argv[0].
    (void)execvp("replacement", args);
#else
    // With a slash, use the requested path without consulting PATH.
    (void)execve("./replacement", args, vars);
#endif
    return 121;
}
