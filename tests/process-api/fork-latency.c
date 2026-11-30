// SPDX-License-Identifier: 0BSD
#define _POSIX_C_SOURCE 200809L
#define _WASI_EMULATED_GETPID 1
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

pid_t __real_fork(void);

static uint64_t nanoseconds(struct timespec time) {
    return (uint64_t)time.tv_sec * UINT64_C(1000000000) + (uint64_t)time.tv_nsec;
}

static uint64_t now(void) {
    struct timespec time;
    if (clock_gettime(CLOCK_REALTIME, &time)) _exit(88);
    return nanoseconds(time);
}

struct clock_bracket {
    uint64_t low, high, wall;
};

// The WebView's WASI realtime clock floors its epoch to a whole second.
// Bracket a kernel mtime update before timing to align it with the resumed
// worker, which uses the native WASI realtime clock on both engines.
static struct clock_bracket wall_reference(void) {
    const char *path = getenv("FORK_LATENCY_CLOCK");
    if (!path || path[0] != '/') _exit(84);
    int fd = open(path, O_CREAT | O_TRUNC | O_WRONLY, 0600);
    if (fd < 0) {
        perror("fork-latency: open clock reference");
        _exit(85);
    }
    uint64_t low = now();
    ssize_t count = write(fd, "x", 1);
    uint64_t high = now();
    struct stat stat;
    if (count != 1 || fstat(fd, &stat) || close(fd)) _exit(86);
    return (struct clock_bracket){low, high, nanoseconds(stat.st_mtim)};
}

// Link this wrapper into both the controlled guest and the real shell.
// The analyzer uses the raw brackets instead of assuming equal clock epochs.
pid_t __wrap_fork(void) {
    const struct clock_bracket parent_clock = wall_reference();
    const uint64_t before = now();
    const pid_t child = __real_fork();
    const uint64_t after = now();
    const int saved_errno = errno;
    if (child >= 0) {
        struct clock_bracket clock = child ? parent_clock : (struct clock_bracket){0};
        char line[240];
        int size = snprintf(line, sizeof(line),
                            "fork-latency %c %ld %zu %" PRIu64 " %" PRIu64 " %" PRIu64 " %" PRIu64 " %" PRIu64 "\n",
                            child ? 'P' : 'C', (long)(child ? child : getpid()),
                            __builtin_wasm_memory_size(0) * (size_t)65536, before, after,
                            clock.low, clock.high, clock.wall);
        if (size <= 0 || (size_t)size >= sizeof(line) || write(STDERR_FILENO, line, (size_t)size) != size)
            _exit(89);
    }
    errno = saved_errno;
    return child;
}

#ifndef FORK_LATENCY_SHELL
int main(int argc, char **argv) {
    if (argc != 2) return 2;
    char *end;
    unsigned long mib = strtoul(argv[1], &end, 10);
    if (*end || (mib != 1 && mib != 8 && mib != 32)) return 2;
    size_t target_pages = mib * 16;
    size_t initial_pages = __builtin_wasm_memory_size(0);
    if (initial_pages > target_pages ||
        (initial_pages < target_pages &&
         __builtin_wasm_memory_grow(0, target_pages - initial_pages) != initial_pages)) return 3;
    // Touch each 4 KiB of the new range before timing; do not time growth or
    // give the large rows the advantage of demand-zero, untouched pages.
    for (size_t offset = initial_pages * 65536; offset < target_pages * 65536; offset += 4096)
        *(volatile unsigned char *)(uintptr_t)offset = 0xa5;

    for (int run = 0; run < 22; ++run) {
        pid_t child = fork();
        if (child < 0) {
            perror("fork-latency: fork");
            return 90;
        }
        if (!child) _exit(0);
        int status;
        pid_t reaped;
        do {
            reaped = waitpid(child, &status, 0);
        } while (reaped < 0 && errno == EINTR);
        if (reaped != child || !WIFEXITED(status) || WEXITSTATUS(status) != 0) return 91;
    }
    return 0;
}
#endif
