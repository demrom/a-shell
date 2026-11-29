#ifndef ASHELL_SYS_RESOURCE_H
#define ASHELL_SYS_RESOURCE_H

#include_next <sys/resource.h>

#ifndef PRIO_PROCESS
#define PRIO_PROCESS 0
#define PRIO_PGRP 1
#define PRIO_USER 2
#define PRIO_MIN (-20)
#define PRIO_MAX 20

#ifdef __cplusplus
extern "C" {
#endif
int getpriority(int, id_t);
int setpriority(int, id_t, int);
#ifdef __cplusplus
}
#endif
#endif

#endif
