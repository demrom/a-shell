#include <setjmp.h>
#include <unistd.h>

static jmp_buf saved;

int main(void) {
    if (setjmp(saved) == 0) {
        if (fork() < 0)
            return 42;
        longjmp(saved, 1);
    }
    return 0;
}
