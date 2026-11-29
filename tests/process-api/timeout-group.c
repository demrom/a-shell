// SPDX-License-Identifier: 0BSD
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <spawn.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

static int witness(const char *run, const char *role, const char *event, pid_t group) {
    char path[64];
    if (snprintf(path, sizeof(path), "%s-%s.%s", run, role, event) >= (int)sizeof(path)) return -1;
    FILE *file = fopen(path, "w");
    if (!file) return -1;
    int written = fprintf(file, "%ld\n", (long)group);
    return fclose(file) == 0 && written > 0 ? 0 : -1;
}

static int member(const char *run, const char *role, int peer) {
    if (peer && setpgid(0, 0) < 0) return 80;
    pid_t group = getpgrp();
    if (group <= 0 || (peer ? group != getpid() : group == getpid())) return 81;
    if (witness(run, role, "ready", group) < 0) return 82;
    struct timespec delay = {.tv_sec = peer ? 10 : 8};
    while (nanosleep(&delay, &delay) < 0) {
        if (errno != EINTR) return 83;
    }
    return witness(run, role, "late", group) < 0 ? 84 : 0;
}

int main(int argc, char **argv) {
    if (argc != 3) return 85;
    const char *run = argv[1];
    if (!strcmp(argv[2], "grandchild")) return member(run, "grandchild", 0);
    if (!strcmp(argv[2], "peer")) return member(run, "peer", 1);
    if (strcmp(argv[2], "child")) return 86;
    pid_t group = getpgrp();
    if (group <= 0 || group == getpid() || witness(run, "child", "ready", group) < 0) return 87;
    char *grandchild[] = {argv[0], argv[1], "grandchild", NULL};
    char *peer[] = {argv[0], argv[1], "peer", NULL};
    pid_t target, neighbor;
    int error = posix_spawn(&target, argv[0], NULL, NULL, grandchild, environ);
    if (!error) error = posix_spawn(&neighbor, argv[0], NULL, NULL, peer, environ);
    if (error) {
        fprintf(stderr, "timeout group witness: spawn: %s\n", strerror(error));
        return 88;
    }
    int status;
    if (waitpid(target, &status, 0) != target || !WIFEXITED(status) || WEXITSTATUS(status)) return 89;
    if (witness(run, "child", "late", group) < 0) return 90;
    return waitpid(neighbor, &status, 0) != neighbor || !WIFEXITED(status) || WEXITSTATUS(status) ? 91 : 0;
}
