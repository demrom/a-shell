#include <setjmp.h>
#include <unistd.h>

static jmp_buf saved;

int main(void) {
    volatile int result = 0;
    if (setjmp(saved) == 0) {
        pid_t pid = fork();
        if (pid < 0)
            return 42;
        result = pid == 0 ? 37 : 38;
        longjmp(saved, 1);
    }
    return result;
}
