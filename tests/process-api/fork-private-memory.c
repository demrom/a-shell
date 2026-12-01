// SPDX-License-Identifier: 0BSD
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <unistd.h>
#ifdef FORK_PRIVATE_MAP_WITNESS
#include <time.h>
#endif

#define WASM_PAGE ((size_t)65536)
#define MAX_PAGES ((size_t)512)

static unsigned char sentinel(size_t offset) {
    return (unsigned char)(1 + (offset / 4096) % 251);
}

static int child_writes_page(size_t offset) {
#ifdef FORK_PRIVATE_SPARSE_WRITES
    // Touch every page for reads, but do not dirty more than the worker's budget.
    return offset % (16 * WASM_PAGE) == 0;
#else
    (void)offset;
    return 1;
#endif
}

int main(void) {
    size_t initial = __builtin_wasm_memory_size(0);
    if (initial >= MAX_PAGES || __builtin_wasm_memory_grow(0, MAX_PAGES - initial) != initial) return 89;
    const size_t start = initial * WASM_PAGE;
    const size_t end = MAX_PAGES * WASM_PAGE;
    for (size_t offset = start; offset < end; offset += 4096)
        *(volatile unsigned char *)(uintptr_t)offset = sentinel(offset);

    pid_t child = fork();
    if (child < 0) {
        perror("fork-private-memory: fork");
        return 90;
    }
    if (child == 0) {
        if (__builtin_wasm_memory_size(0) != MAX_PAGES) _Exit(91);
#ifdef FORK_PRIVATE_MAP_WITNESS
        fputs("fork-private-map-ready\n", stderr);
        fflush(stderr);
        struct timespec delay = { .tv_sec = 18, .tv_nsec = 0 };
        while (nanosleep(&delay, &delay) < 0) {
            if (errno != EINTR) _Exit(100);
        }
#endif
        for (size_t offset = start; offset < end; offset += 4096) {
            volatile unsigned char *byte = (volatile unsigned char *)(uintptr_t)offset;
            if (*byte != sentinel(offset)) _Exit(92);
            if (child_writes_page(offset)) *byte ^= 0xff;
        }
        if (__builtin_wasm_memory_grow(0, 1) != MAX_PAGES) _Exit(93);
        volatile unsigned char *tail = (volatile unsigned char *)(uintptr_t)end;
        if (tail[0] || tail[WASM_PAGE - 1]) _Exit(94);
        tail[WASM_PAGE - 1] = 0x37;
        for (size_t offset = start; offset < end; offset += 4096) {
            unsigned char expected = sentinel(offset);
            if (child_writes_page(offset)) expected ^= 0xff;
            if (*(volatile unsigned char *)(uintptr_t)offset != expected) _Exit(95);
        }
        if (tail[WASM_PAGE - 1] != 0x37) _Exit(96);
        _Exit(3);
    }

    int status;
    pid_t waited;
    do { waited = waitpid(child, &status, 0); } while (waited < 0 && errno == EINTR);
    if (waited != child || !WIFEXITED(status) || WEXITSTATUS(status) != 3) {
        if (waited < 0) perror("fork-private-memory: waitpid");
        else if (waited == child && WIFEXITED(status)) fprintf(stderr, "fork-private-memory: child exit %d\n", WEXITSTATUS(status));
        else if (waited == child && WIFSIGNALED(status)) fprintf(stderr, "fork-private-memory: child signal %d\n", WTERMSIG(status));
        return 97;
    }
    if (__builtin_wasm_memory_size(0) != MAX_PAGES) return 98;
    for (size_t offset = start; offset < end; offset += 4096)
        if (*(volatile unsigned char *)(uintptr_t)offset != sentinel(offset)) return 99;
    return puts("process-fork-private-memory-ok") < 0;
}
