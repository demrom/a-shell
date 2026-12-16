// SPDX-License-Identifier: 0BSD
#include <spawn.h>
#include <string.h>
#include <sys/wait.h>

extern char **environ;

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    const char *mode = argv[1];
    int pgroup = !strcmp(mode, "group-pgroup");
    int legacy = !strcmp(mode, "group-legacy-hup");
    posix_spawnattr_t attributes;
    if (posix_spawnattr_init(&attributes) ||
        posix_spawnattr_setflags(&attributes, pgroup ? POSIX_SPAWN_SETPGROUP : POSIX_SPAWN_SETSID) ||
        (pgroup && posix_spawnattr_setpgroup(&attributes, 37))) return 19;
    char *args[] = {"./spawn-overlay.wasm", legacy ? "child-hup" : "child-ignored", NULL};
    pid_t pid;
    int error = posix_spawn(&pid, args[0], NULL, &attributes, args, environ);
    posix_spawnattr_destroy(&attributes);
    if (error) return 20;
    int status;
    return waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status) != 0;
}
