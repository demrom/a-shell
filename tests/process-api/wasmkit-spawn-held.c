// SPDX-License-Identifier: 0BSD
#include <ashell/process.h>
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

int main(void) {
    int io = open("io", O_RDWR | O_CREAT | O_EXCL, 0600);
    if (io < 3 || write(io, "ABC", 3) != 3 || lseek(io, 1, SEEK_SET) != 1) return 80;
    char *args[] = {"literal 'argv zero'", "", "quoted ; $HOME", NULL};
    char *env[] = {"TYPED_ARGUMENT=value 'with quotes'", "TYPED_EXACT_FDS=1", "TYPED_HELD_IMAGE=1", "REPEATED=one", "REPEATED=two", NULL};
    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions) || posix_spawn_file_actions_adddup2(&actions, io, 1) ||
        posix_spawn_file_actions_adddup2(&actions, io, 50) || posix_spawn_file_actions_addclose(&actions, 0) ||
        posix_spawn_file_actions_addclose(&actions, 2) || posix_spawn_file_actions_addclose(&actions, io)) return 89;
    pid_t child = -1;
    int32_t result = posix_spawn(&child, "bad", &actions, NULL, args, env);
    if (result != ENOEXEC || child != -1) return 81;
    result = posix_spawn(&child, "no-entry", &actions, NULL, args, env);
    if (result != ENOEXEC || child != -1) return 91;
    if (setenv("PATH", "missing:", 1)) return 90;
    result = posix_spawnp(&child, "guest", &actions, NULL, args, env);
    if (result != 0 || child < 128 || posix_spawn_file_actions_destroy(&actions)) return 82;
    int status = -1;
    do { result = ashell_process_wait(child, ASHELL_WAIT_PEEK, NULL); } while (result == 0);
    if (result != child || ashell_process_wait(child, ASHELL_WAIT_PEEK, NULL) != child) return 83;
    if (waitpid(child, &status, 0) != child || !WIFEXITED(status) || WEXITSTATUS(status) != 127) return 84;
    if (waitpid(child, &status, 0) != -1 || errno != ECHILD) return 85;
    if (lseek(io, 0, SEEK_CUR) != 3) return 86;
    char buffer[3];
    if (pread(io, buffer, sizeof(buffer), 0) != sizeof(buffer) || memcmp(buffer, "AWC", sizeof(buffer))) return 87;
    return close(io) != 0 ? 88 : 0;
}
