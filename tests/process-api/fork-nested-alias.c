// SPDX-License-Identifier: 0BSD
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <unistd.h>

static volatile unsigned char *interior;
static int parent_to_child[2], child_to_parent[2];

static int read_byte(int fd, unsigned char expected) {
    unsigned char observed;
    ssize_t count;
    do { count = read(fd, &observed, 1); } while (count < 0 && errno == EINTR);
    return count == 1 && observed == expected ? 0 : -1;
}

__attribute__((noinline)) static pid_t leaf(volatile unsigned char *alias) {
    pid_t pid = fork();
    if (pid >= 0 && (alias != interior || *alias != 'I')) _exit(91);
    return pid;
}

__attribute__((noinline)) static pid_t middle(volatile unsigned char *object, unsigned offset) {
    volatile unsigned char *volatile alias = object + offset;
    pid_t pid = leaf(alias);
    if (pid >= 0 && (alias != interior || *alias != 'I' || object[0] != 'H')) _exit(92);
    return pid;
}

int main(int argc, char **argv) {
    if (argc != 2 || argv[1][0] < '2' || argv[1][0] > '6' || argv[1][1]) return 89;
    unsigned offset = (unsigned)(argv[1][0] - '0');
    unsigned char *block = calloc(8, 1);
    if (!block || pipe(parent_to_child) || pipe(child_to_parent)) return 89;
    int marker = open("fork-nested-entered", O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (marker < 0 || write(marker, "B", 1) != 1 || close(marker)) return 89;
    block[0] = 'H';
    interior = block + offset;
    *interior = 'I';
    pid_t child = middle(block, offset);
    if (child < 0) {
        int error = errno;
        fprintf(stderr, "process-fork-nested-alias: fork errno=%d\n", error);
        return 90;
    }
    if (!child) {
        if (close(parent_to_child[1]) || close(child_to_parent[0])) _exit(93);
        *interior = 'C';
        if (block[offset] != 'C' || write(child_to_parent[1], "C", 1) != 1 ||
            read_byte(parent_to_child[0], 'P') || block[offset] != 'C' || block[0] != 'H' ||
            write(child_to_parent[1], "R", 1) != 1) _exit(94);
        _exit(3);
    }
    if (close(parent_to_child[0]) || close(child_to_parent[1])) return 95;
    if (read_byte(child_to_parent[0], 'C') || *interior != 'I') return 96;
    *interior = 'P';
    if (write(parent_to_child[1], "P", 1) != 1 || close(parent_to_child[1]) ||
        read_byte(child_to_parent[0], 'R') || close(child_to_parent[0]) ||
        block[offset] != 'P' || block[0] != 'H') return 97;
    free(block);
    int status = -1;
    pid_t waited;
    do { waited = waitpid(child, &status, 0); } while (waited < 0 && errno == EINTR);
    if (waited != child || !WIFEXITED(status) || WEXITSTATUS(status) != 3) return 98;
    if (waitpid(child, NULL, WNOHANG) != -1 || errno != ECHILD) return 99;
    return puts("process-fork-nested-alias-ok") < 0;
}
