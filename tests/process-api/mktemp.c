// SPDX-License-Identifier: 0BSD
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

int main(void) {
    char invalid[] = "tempXXXX";
    if (mktemp(invalid) || errno != EINVAL || invalid[0]) return 1;

    char first[] = "owned.XXXXXX";
    struct stat st;
    if (mktemp(first) != first || strncmp(first, "owned.", 6) ||
        strlen(first) != 12 || strcmp(first, "owned.XXXXXX") == 0) return 2;
    if (lstat(first, &st) != -1 || errno != ENOENT) return 3;
    int fd = open(first, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (fd < 0 || close(fd)) return 4;

    char second[] = "owned.XXXXXX";
    if (mktemp(second) != second || strcmp(first, second) == 0) return 5;
    if (lstat(second, &st) != -1 || errno != ENOENT) return 6;

    char not_directory[sizeof(first) + sizeof("/child.XXXXXX")];
    snprintf(not_directory, sizeof(not_directory), "%s/child.XXXXXX", first);
    errno = 0;
    if (mktemp(not_directory) || errno != ENOTDIR || not_directory[0]) return 7;
    if (unlink(first)) return 8;
    return puts("process-mktemp-ok") < 0;
}
