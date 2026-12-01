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
    const struct {
        int (*set)(uint32_t);
        uint32_t value;
        int allowed;
    } setters[] = {
        {setuid, actual[0], actual[0] == actual[1]},
        {setgid, actual[2], actual[2] == actual[3]},
        {seteuid, actual[1], 1},
        {setegid, actual[3], 1},
        {setuid, actual[0] ^ 1, 0},
        {setgid, actual[2] ^ 1, 0},
        {seteuid, actual[1] ^ 1, 0},
        {setegid, actual[3] ^ 1, 0},
        {setuid, actual[1], actual[0] == actual[1]},
        {setgid, actual[3], actual[2] == actual[3]},
    };
    for (size_t i = 0; i < sizeof(setters) / sizeof(setters[0]); i++) {
        errno = 0;
        int result = setters[i].set(setters[i].value);
        if (setters[i].allowed ? result != 0 : result != -1 || errno != EPERM) {
            fprintf(stderr, "identity setter[%zu]: got %d, errno %d\n", i, result, errno);
            return 6;
        }
    }
    if (getuid() != actual[0] || geteuid() != actual[1] ||
        getgid() != actual[2] || getegid() != actual[3]) return 7;
#endif
    return puts("process-identity-ok") < 0;
}
