#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>

int main(void) {
    int ready = open("ready", O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (ready < 0 || write(ready, "ready\n", 6) != 6 || close(ready) != 0) {
        perror("blocking guest ready");
        return 90;
    }
    for (int i = 0; i < 600; i++) {
        int release = open("release", O_RDONLY);
        if (release >= 0) {
            close(release);
            return 42;
        }
        if (errno != ENOENT) return 91;
        struct timespec interval = {0, 50000000};
        if (nanosleep(&interval, NULL) != 0 && errno != EINTR) return 92;
    }
    return 93;
}
