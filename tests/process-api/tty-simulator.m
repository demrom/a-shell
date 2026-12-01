// Run tty.wasm with a real PTY, the real command framework and the host broker.
#import <Foundation/Foundation.h>
#include <ios_system/ios_system.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <util.h>
#include <unistd.h>

int wasmkit(int argc, char **argv);

// This executable cannot create ExtensionKit leases. No terminal operation
// should contact that boundary; all terminal and process-domain logic is real.
void herdr_extension_connect(void (^reply)(NSXPCConnection *, NSError *)) { abort(); }
void herdr_extension_disconnect(NSXPCConnection *connection) { abort(); }
int herdr_extension_observe(NSXPCConnection *connection, pid_t pid, void (^reply)(int)) { abort(); }

int main(int argc, char **argv) {
    if (argc != 2) return 64;
    int master, slave;
    if (openpty(&master, &slave, NULL, NULL, NULL) != 0) { perror("openpty"); return 65; }
    struct termios before, after;
    if (tcgetattr(slave, &before) != 0) return 66;
    before.c_lflag = (before.c_lflag | ECHO) & ~(ISIG | TOSTOP);
    if (tcsetattr(slave, TCSANOW, &before) != 0) return 67;
    FILE *input = fdopen(slave, "r"), *output = fdopen(dup(slave), "w");
    if (!input || !output) return 68;
    setvbuf(output, NULL, _IONBF, 0);
    static const char session[] = "tty-simulator";
    initializeEnvironment();
    ios_switchSession(session);
    ios_setStreams(input, output, stderr);
    ios_useNativeTTY(true);
    thread_stdin = input;
    thread_stdout = output;
    thread_stderr = stderr;
    char *args[] = {"wasmkit", argv[1], "local", NULL};
    int status = wasmkit(3, args);
    if (status != 0) { fprintf(stderr, "tty guest exited %d\n", status); return status; }
    if (tcgetattr(slave, &after) != 0 || before.c_lflag != after.c_lflag) return 69;
    char text[128] = {0};
    if (fcntl(master, F_SETFL, O_NONBLOCK) != 0) return 70;
    ssize_t count = read(master, text, sizeof(text) - 1);
    if (count <= 0 || !strstr(text, "process-tty-ok")) return 70;
    puts("process-tty-simulator-ok");
    return 0;
}
