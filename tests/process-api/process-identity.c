// SPDX-License-Identifier: 0BSD
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#ifdef __wasi__
#include <ashell/process.h>
#include <errno.h>
#endif

int main(int argc, char **argv) {
    if (argc != 5) return 2;
    const uint32_t actual[] = { getuid(), geteuid(), getgid(), getegid() };
    for (int i = 0; i < 4; ++i) {
        char *end;
        unsigned long long expected = strtoull(argv[i + 1], &end, 10);
        if (argv[i + 1] == end || *end || expected != actual[i]) {
            fprintf(stderr, "identity[%d]: got %u, expected %s\n", i, actual[i], argv[i + 1]);
            return 3;
        }
    }
#ifdef __wasi__
    if (ashell_process_identity(NULL) != -EFAULT) return 4;
    if (ashell_process_identity((uint32_t *)(uintptr_t)0xfffffffc) != -EFAULT) return 5;
#endif
    return puts("process-identity-ok") < 0;
}
