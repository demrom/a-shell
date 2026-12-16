#ifndef ASHELL_PROCESS_SIGNALS_H
#define ASHELL_PROCESS_SIGNALS_H

#include <stdint.h>
#include <__typedef_sigset_t.h>

// Optional: process.c links without the guest signal layer. signals.c can
// also link alone for programs that only need a guest-local alarm.
typedef int32_t (*ashell_wait_function)(int32_t, uint32_t, int32_t *);
__attribute__((weak)) void ashell_signal_watch_child(int32_t, int32_t, ashell_wait_function);
__attribute__((weak)) void ashell_signal_watch_fork(void);
__attribute__((weak)) int ashell_signal_raise_if_handled(int);
// Return whether the current state needs an override of the broker's inherited state.
__attribute__((weak)) int ashell_spawn_signals(sigset_t *mask, sigset_t *ignored);

#endif
