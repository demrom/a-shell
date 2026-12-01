#include <ashell/process.h>
#include <stdlib.h>
#include <unistd.h>

static uint32_t identity(unsigned index) {
    uint32_t ids[4];
    // The POSIX identity getters have no error return. Fail closed rather
    // than claim an identity on a host that failed the required ABI call.
    if (ashell_process_identity(ids) != 0) abort();
    return ids[index];
}

uid_t getuid(void) { return identity(0); }
uid_t geteuid(void) { return identity(1); }
gid_t getgid(void) { return identity(2); }
gid_t getegid(void) { return identity(3); }
