// SPDX-License-Identifier: 0BSD
#include <errno.h>
#include <stdio.h>
#include <unistd.h>

int main(void) {
    gid_t group = 42;
    if (getgroups(-1, NULL) != -1 || errno != EINVAL) return 1;
    if (getgroups(0, NULL) != -1 || errno != ENOTSUP) return 2;
    if (getgroups(1, &group) != -1 || errno != ENOTSUP || group != 42) return 3;
    if (getlogin() != NULL || errno != ENXIO) return 4;
    return puts("process-guest-login-ok") < 0;
}
