#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <stdio.h>
#include <unistd.h>

extern char **environ;

int main(int argc, char **argv) {
    if (argc != 2) return 90;
    char *args[] = {"sh", "-c", "printf '<%s><%s>\\n' \"$0\" \"$1\"; exit 23",
                    "registered-exec", "literal ; argument", NULL};
    if (argv[1][0] == '/') execve(argv[1], args, environ);
    else execvp(argv[1], args);
    int error = errno;
    fprintf(stderr, "registered shell exec returned: errno=%d\n", error);
    return error == EACCES ? 91 : 92;
}
