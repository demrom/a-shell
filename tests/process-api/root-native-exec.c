// SPDX-License-Identifier: 0BSD
#include <errno.h>
#include <stdio.h>
#include <unistd.h>

#ifdef __wasi__
int main(void) {
    pid_t pid = getpid();
    if (pid < 128) return 81;
    char *missing[] = {"ashell-absent-native-exec-witness", NULL};
    errno = 0;
    int result = execvp(missing[0], missing);
    int exec_errno = errno;
    pid_t after = getpid();
    if (result != -1 || exec_errno != ENOENT || after != pid) {
        fprintf(stderr, "missing execvp: result=%d errno=%d pid_before=%ld pid_after=%ld\n",
                result, exec_errno, (long)pid, (long)after);
        return 83;
    }
    if (printf("%ld\n", (long)pid) < 0 || fflush(stdout)) return 82;
    char *args[] = {"native-exec-witness", "argument with spaces", "", NULL};
    execvp(args[0], args);
    fprintf(stderr, "native execvp returned: errno=%d\n", errno);
    return 84;
}
#else
#include <dlfcn.h>
#include <string.h>

extern __thread FILE *thread_stdin, *thread_stdout, *thread_stderr;

int native_exec_witness(int argc, char **argv) {
    // Resolve a-Shell's POSIX entry point, not Mach-O's libSystem binding.
    void *runtime = dlopen("@rpath/ios_system.framework/ios_system", RTLD_LAZY | RTLD_NOLOAD);
    if (!runtime) return 90;
    pid_t (*logical_pid)(void) = dlsym(runtime, "getpid");
    dlclose(runtime);
    if (!logical_pid) return 90;
    fprintf(thread_stdout, "%ld\n", (long)logical_pid());
    char line[32];
    if (!fgets(line, sizeof(line), thread_stdin) || strcmp(line, "inherited stdin\n")) return 91;
    if (argc != 3 || strcmp(argv[1], "argument with spaces") || argv[2][0]) return 92;
    if (access("input", F_OK)) return 93;
    fputs("native-exec-stderr\n", thread_stderr);
    return 42;
}
#endif
