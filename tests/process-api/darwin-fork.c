// SPDX-License-Identifier: 0BSD
#include <dlfcn.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

// Query libSystem directly: a link to _fork would test the runtime wrapper
// instead. Do not run child-side libc code other than _exit after a real fork.
int darwin_fork_main(int argc, char **argv) {
    (void)argc;
    (void)argv;
    void *system = dlopen("/usr/lib/libSystem.B.dylib", RTLD_NOW | RTLD_LOCAL | RTLD_FIRST);
    if (!system) {
        fprintf(stderr, "libSystem: %s\n", dlerror());
        return 90;
    }
    pid_t (*real_fork)(void) = (pid_t (*)(void))dlsym(system, "fork");
    Dl_info owner;
    if (!real_fork || !dladdr((const void *)real_fork, &owner) ||
        strncmp(owner.dli_fname, "/usr/lib/system/", sizeof("/usr/lib/system/") - 1) != 0) {
        fprintf(stderr, "cannot resolve fork from a Darwin system library\n");
        return 91;
    }
    errno = 0;
    pid_t child = real_fork();
    if (!child) _exit(0);
    int error = errno;
    printf("darwin-fork owner=%s rc=%ld errno=%d\n", owner.dli_fname, (long)child, error);
    fflush(stdout);
    if (child > 0) {
        // Resolve the matching kernel wait entry point, not ios_system's wait.
        pid_t (*real_wait)(pid_t, int *, int) =
            (pid_t (*)(pid_t, int *, int))dlsym(system, "waitpid");
        if (real_wait) {
            while (real_wait(child, NULL, 0) < 0 && errno == EINTR) {}
        }
        return 92;
    }
    return 0;
}
