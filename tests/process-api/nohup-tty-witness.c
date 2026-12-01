// SPDX-License-Identifier: 0BSD
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    int terminals = !!isatty(0) + 2 * !!isatty(1) + 4 * !!isatty(2);
    if (argc == 2 && !strcmp(argv[1], "control")) return terminals == 7 ? 0 : 80 + terminals;
    if (argc != 1 || terminals) return 90 + terminals;
    static const char out[] = "process-nohup-stdout\n";
    static const char err[] = "process-nohup-stderr\n";
    return write(1, out, sizeof out - 1) == sizeof out - 1 &&
           write(2, err, sizeof err - 1) == sizeof err - 1 ? 0 : 98;
}
