/* Simulator test dylib: fail the external allocator, not the Wasmtime CLI. */
#include <errno.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

static unsigned long allowed;
static atomic_ulong attempts;

__attribute__((constructor)) static void read_budget(void) {
    const char *value = getenv("WASMTIME_TEST_ALLOWED_RESERVATIONS");
    if (value) allowed = strtoul(value, NULL, 10);
}

static void *limited_mmap(void *address, size_t length, int prot, int flags, int fd, off_t offset) {
    if ((flags & MAP_ANON) && length >= UINT64_C(0x100000000) &&
        atomic_fetch_add_explicit(&attempts, 1, memory_order_relaxed) >= allowed) {
        static const char receipt[] = "fixture refused an anonymous mmap >= 4 GiB\n";
        (void)write(STDERR_FILENO, receipt, sizeof receipt - 1);
        errno = ENOMEM;
        return MAP_FAILED;
    }
    return mmap(address, length, prot, flags, fd, offset);
}

__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *replacement, *original; } interpose = { limited_mmap, mmap };
