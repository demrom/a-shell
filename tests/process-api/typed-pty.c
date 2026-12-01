// SPDX-License-Identifier: 0BSD
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <util.h>
#include "herdr_pane.h"

__attribute__((visibility("default"))) int typed_pty_main(int argc, char **argv) {
    if (argc < 5) return 80;
    FILE *log = fopen(argv[2], "w");
    if (!log) return 81;
    int result = 82, cwd = -1, image = -1, master = -1, slave = -1, dev = -1;
    void *scope = NULL, *handle = NULL;
    void *(*new_scope)(void) = dlsym(RTLD_DEFAULT, "herdr_host_registered_scope");
    void (*retire)(void *) = dlsym(RTLD_DEFAULT, "herdr_host_retire_registered_scope");
    void (*free_scope)(void *) = dlsym(RTLD_DEFAULT, "herdr_host_release_registered_scope");
    int (*prepare)(void *, const char *, const char *const *, int, int, const char *const *,
                   const herdr_process_descriptor *, size_t, const void *, size_t, void **) =
        dlsym(RTLD_DEFAULT, "herdr_host_prepare_registered_child");
    int (*commit)(void *, pid_t *) = dlsym(RTLD_DEFAULT, "herdr_host_commit_registered_child");
    int (*reap)(void *, int *) = dlsym(RTLD_DEFAULT, "herdr_host_reap_registered_child");
    void (*release)(void *) = dlsym(RTLD_DEFAULT, "herdr_host_release_registered_child");
    if (!new_scope || !retire || !free_scope || !prepare || !commit || !reap || !release) goto cleanup;
    cwd = open(argv[1], O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    image = cwd < 0 ? -1 : openat(cwd, argv[4], O_RDONLY | O_CLOEXEC);
    if (cwd < 0 || image < 0) { fprintf(log, "open=%d\n", errno); goto cleanup; }
    if (openpty(&master, &slave, NULL, NULL, NULL)) { fprintf(log, "openpty=%d\n", errno); goto cleanup; }
    fprintf(log, "slave_tty=%d\n", isatty(slave));
    dev = open("/dev", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dev < 0) { fprintf(log, "open-dev=%d\n", errno); goto cleanup; }
    herdr_process_descriptor slots[] = {
        {slave, 0, HERDR_PROCESS_READ},
        {slave, 1, HERDR_PROCESS_WRITE},
        {slave, 2, HERDR_PROCESS_WRITE},
        {cwd, 3, 0},
        {dev, 4, 0},
    };
    const unsigned char exact[] = {
        255, 255, 255, 255, 254, 255, 255, 255,
        3, 0, 0, 0, 2, 0, 0, 0, '.', 0,
        4, 0, 0, 0, 5, 0, 0, 0, '/', 'd', 'e', 'v', 0,
    };
    const char *env[] = {"PATH=/usr/bin:/bin", "LC_ALL=C", NULL};
    scope = new_scope();
    if (!scope) goto cleanup;
    int error = prepare(scope, argv[3], (const char *const *)(argv + 3), cwd, image, env, slots, sizeof(slots) / sizeof(*slots), exact, sizeof(exact), &handle);
    fprintf(log, "prepare=%d\n", error);
    if (error || !handle) goto cleanup;
    pid_t pid = -1;
    error = commit(handle, &pid);
    fprintf(log, "commit=%d pid=%d\n", error, pid);
    if (error) goto cleanup;
    close(slave);
    slave = -1;
    int status = 0;
    for (int i = 0; i < 200; ++i) {
        int received = reap(handle, &status);
        if (received < 0) { fprintf(log, "reap=%d\n", received); goto cleanup; }
        if (received == 1) {
            fprintf(log, "status=%d\n", status);
            result = WIFEXITED(status) ? WEXITSTATUS(status) : 83;
            goto cleanup;
        }
        const struct timespec pause = {.tv_nsec = 20000000};
        nanosleep(&pause, NULL);
    }
    fprintf(log, "reap=timeout\n");
cleanup:
    if (master >= 0) {
        char bytes[256];
        int flags = fcntl(master, F_GETFL);
        if (flags >= 0 && !fcntl(master, F_SETFL, flags | O_NONBLOCK)) {
            ssize_t count;
            while ((count = read(master, bytes, sizeof(bytes))) > 0) fwrite(bytes, 1, (size_t)count, log);
        }
        close(master);
    }
    if (slave >= 0) close(slave);
    if (cwd >= 0) close(cwd);
    if (dev >= 0) close(dev);
    if (image >= 0) close(image);
    if (handle) release(handle);
    if (scope) { retire(scope); free_scope(scope); }
    fclose(log);
    return result;
}
