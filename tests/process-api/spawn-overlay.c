// SPDX-License-Identifier: 0BSD
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>

extern char **environ;

static int signal_state(int blocked, int ignored) {
    struct sigaction action;
    sigset_t mask;
    if (sigaction(SIGTERM, NULL, &action) || sigprocmask(SIG_BLOCK, NULL, &mask)) return 1;
    return action.sa_handler != (ignored ? SIG_IGN : SIG_DFL) || sigismember(&mask, SIGTERM) != blocked;
}

static int search(const char *mode) {
    int native = !strcmp(mode, "native");
    int denied = !strcmp(mode, "denied");
    if (setenv("PATH", "fixture-path:missing-directory", 1)) return 8;
    posix_spawnattr_t attributes;
    if (posix_spawnattr_init(&attributes) || posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSIGMASK)) return 9;
    sigset_t mask;
    sigemptyset(&mask);
    sigaddset(&mask, SIGTERM);
    if (posix_spawnattr_setsigmask(&attributes, &mask)) return 9;
    char *stock[] = {"sh", "-c", "exit 17", NULL};
    char *file[] = {denied ? "denied-name" : "missing-name", NULL};
    char **args = native ? stock : file;
    pid_t pid = -1;
    int error = posix_spawnp(&pid, args[0], NULL, native ? NULL : &attributes, args, environ);
    int expected = native ? 0 : denied ? EACCES : ENOENT;
    if (error != expected || (!native && pid != -1)) {
        fprintf(stderr, "%s: posix_spawnp returned %s, expected %s\n", mode, strerror(error), strerror(expected));
        return 10;
    }
    if (native) {
        int status;
        if (waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status) != 17) return 11;
    }
    return 0;
}

static int configure_term(int ignore, int block) {
    sigset_t term;
    sigemptyset(&term);
    sigaddset(&term, SIGTERM);
    return signal(SIGTERM, ignore ? SIG_IGN : SIG_DFL) == SIG_ERR ||
        sigprocmask(block ? SIG_BLOCK : SIG_UNBLOCK, &term, NULL);
}

static int fill_actions(posix_spawn_file_actions_t *actions) {
    if (posix_spawn_file_actions_init(actions)) return 1;
    for (int i = 0; i < 4096; i++) {
        if (posix_spawn_file_actions_adddup2(actions, 0, 0)) return 1;
    }
    return posix_spawn_file_actions_adddup2(actions, 0, 0) != E2BIG;
}

static int spawn_with_actions(const char *mode) {
    int inherited = !strcmp(mode, "limit-inherited");
    int changed = !strcmp(mode, "limit-changed");
    int explicit = !strcmp(mode, "limit-explicit");
    // Restore the original nonzero state to distinguish equality from a dirty flag.
    if (inherited && (configure_term(0, 0) || configure_term(1, 1))) return 12;
    if (changed && configure_term(1, 1)) return 12;

    posix_spawnattr_t attributes;
    if (posix_spawnattr_init(&attributes)) return 13;
    if (explicit) {
        sigset_t term;
        sigemptyset(&term);
        sigaddset(&term, SIGTERM);
        if (posix_spawnattr_setsigmask(&attributes, &term) ||
            posix_spawnattr_setsigdefault(&attributes, &term) ||
            posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)) return 13;
    }
    posix_spawn_file_actions_t actions;
    if (fill_actions(&actions)) return 14;

    char *args[] = {"./spawn-overlay.wasm",
                    inherited || changed ? "child-ignored" : explicit ? "child-blocked" : "child-default", NULL};
    pid_t pid = -1;
    int error = posix_spawn(&pid, args[0], &actions, inherited || explicit ? &attributes : NULL, args, environ);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attributes);
    if (error) {
        fprintf(stderr, "%s: posix_spawn returned %s for 4096 actions\n", mode, strerror(error));
        return 15;
    }
    int status;
    return waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status) != 0;
}

static int spawn_path_with_actions(const char *mode) {
    int native = !strcmp(mode, "path-limit-native") || !strcmp(mode, "path-limit-unreadable");
    int expected = 0;
    char *command = "sh";
    if (!strcmp(mode, "path-limit-invalid")) expected = ENOEXEC;
    if (!strcmp(mode, "path-limit-missing")) {
        expected = ENOENT;
        command = "missing-name";
    }
    if (!strcmp(mode, "path-limit-denied")) {
        expected = EACCES;
        command = "denied-name";
    }
    if (setenv("PATH", "fixture-path:missing-directory", 1) || configure_term(0, 1)) return 16;
    posix_spawn_file_actions_t actions;
    if (fill_actions(&actions)) return 16;

    char *stock[] = {command, "-c", "exit 17", NULL};
    char *image[] = {command, "child-blocked", NULL};
    pid_t pid = -1;
    int result = posix_spawnp(&pid, command, &actions, NULL, native ? stock : image, environ);
    posix_spawn_file_actions_destroy(&actions);
    if (result != expected || (expected && pid != -1)) {
        fprintf(stderr, "%s: posix_spawnp returned %s for 4096 actions, expected %s\n",
                mode, strerror(result), strerror(expected));
        return 17;
    }
    if (expected) return 0;
    int status;
    return waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status) != (native ? 17 : 0);
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    if (!strncmp(argv[1], "path-limit-", 11)) return spawn_path_with_actions(argv[1]);
    if (!strcmp(argv[1], "missing") || !strcmp(argv[1], "denied") || !strcmp(argv[1], "native")) return search(argv[1]);
    if (!strncmp(argv[1], "limit-", 6)) return spawn_with_actions(argv[1]);
    if (!strcmp(argv[1], "child-hup")) {
        struct sigaction action;
        return sigaction(SIGHUP, NULL, &action) || action.sa_handler != SIG_IGN || signal_state(0, 0);
    }
    if (!strcmp(argv[1], "child-blocked")) return signal_state(1, 0);
    if (!strcmp(argv[1], "child-ignored")) return signal_state(1, 1);
    if (!strcmp(argv[1], "child-default")) return signal_state(0, 0);
    int ignore = !strcmp(argv[1], "ignore");
    if (!ignore && strcmp(argv[1], "default")) return 2;
    if (configure_term(ignore, ignore) || signal_state(ignore, ignore)) return 3;
    posix_spawnattr_t attributes;
    if (posix_spawnattr_init(&attributes)) return 4;
    char *args[] = {"./spawn-overlay.wasm", ignore ? "child-ignored" : "child-default", NULL};
    pid_t child;
    int error = posix_spawn(&child, args[0], NULL, ignore ? NULL : &attributes, args, environ);
    if (error) {
        fprintf(stderr, "spawn returned %s\n", strerror(error));
        return 5;
    }
    int status;
    if (waitpid(child, &status, 0) != child || !WIFEXITED(status)) return 6;
    if (WEXITSTATUS(status)) {
        fprintf(stderr, "child inherited the wrong signal state (%s)\n", argv[1]);
        return 7;
    }
    return signal_state(ignore, ignore);
}
