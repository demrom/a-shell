#ifndef ASHELL_SYS_WAIT_H
#define ASHELL_SYS_WAIT_H

#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

#define WNOHANG 1
#define WUNTRACED 2 /* Stopped-child notifications are not implemented by the host. */
#define WIFSTOPPED(status) (((status) & 0xff) == 0x7f)
#define WSTOPSIG(status) WEXITSTATUS(status)
#define WIFCONTINUED(status) ((status) == 0xffff) /* The host does not emit continued-child events. */
#define WEXITSTATUS(status) (((status) >> 8) & 0xff)
#define WTERMSIG(status) ((status) & 0x7f)
#define WIFEXITED(status) (WTERMSIG(status) == 0)
#define WIFSIGNALED(status) (WTERMSIG(status) != 0 && !WIFSTOPPED(status) && !WIFCONTINUED(status))

pid_t waitpid(pid_t, int *, int);
pid_t wait(int *);

struct rusage;
pid_t wait3(int *, int, struct rusage *);

#ifdef __cplusplus
}
#endif

#endif
