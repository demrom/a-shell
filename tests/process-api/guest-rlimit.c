// SPDX-License-Identifier: 0BSD
#include <errno.h>
#include <stdio.h>
#include <sys/resource.h>

int main(void) {
    struct rlimit limits = {123, RLIM_INFINITY};
    const int resources[] = {RLIMIT_CPU, RLIMIT_FSIZE, RLIMIT_DATA, RLIMIT_STACK,
                             RLIMIT_CORE, RLIMIT_RSS, RLIMIT_NPROC, RLIMIT_NOFILE,
                             RLIMIT_MEMLOCK, RLIMIT_AS};
    for (unsigned i = 0; i < sizeof(resources) / sizeof(resources[0]); ++i) {
        if (getrlimit(resources[i], &limits) != -1 || errno != EINVAL ||
            limits.rlim_cur != 123 || limits.rlim_max != RLIM_INFINITY) return 1;
        if (setrlimit(resources[i], &limits) != -1 || errno != EPERM) return 2;
    }
    if (getrlimit(-1, &limits) != -1 || errno != EINVAL ||
        setrlimit(RLIM_NLIMITS, &limits) != -1 || errno != EINVAL) return 3;
    if (setrlimit(RLIMIT_NOFILE, NULL) != -1 || errno != EFAULT) return 4;
    limits.rlim_max = 100;
    if (setrlimit(RLIMIT_NOFILE, &limits) != -1 || errno != EINVAL) return 5;
    return puts("process-guest-rlimit-ok") < 0;
}
