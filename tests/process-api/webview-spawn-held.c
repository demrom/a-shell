// SPDX-License-Identifier: 0BSD
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

int main(void) {
    int fds[2];
    if (chdir("nested") || close(3) || pipe(fds) || fcntl(fds[1], F_SETFD, FD_CLOEXEC)) return 80;
    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions) || posix_spawn_file_actions_adddup2(&actions, fds[1], 1) ||
        posix_spawn_file_actions_addclose(&actions, fds[0]) || posix_spawn_file_actions_addclose(&actions, 0)) return 81;
    char *args[] = {"literal 'argv zero'", "", NULL};
    char *env[] = {"REPEATED=one", "REPEATED=two", NULL};
    pid_t child = -1;
    if (posix_spawn(&child, "absent", &actions, NULL, args, env) != ENOENT || child != -1 ||
        posix_spawn(&child, "bad", &actions, NULL, args, env) != ENOEXEC || child != -1) return 82;
    if (posix_spawn(&child, "guest", &actions, NULL, args, env) || child < 128) return 83;
    if (posix_spawn_file_actions_destroy(&actions) || close(fds[1]) || close(4)) return 84;
    int status;
    if (waitpid(child, &status, 0) != child || !WIFEXITED(status) || WEXITSTATUS(status) != 127) return 85;
    if (waitpid(child, &status, WNOHANG) != -1 || errno != ECHILD) return 86;
    char byte;
    if (read(fds[0], &byte, 1) != 1 || byte != 'B' || read(fds[0], &byte, 1) != 0 || close(fds[0])) return 87;
    const char witness[] = "process-webview-held-spawn-ok\n";
    return write(1, witness, strlen(witness)) != strlen(witness);
}
