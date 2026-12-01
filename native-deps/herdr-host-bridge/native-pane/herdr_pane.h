#ifndef HERDR_NATIVE_PANE_H
#define HERDR_NATIVE_PANE_H

#include <errno.h>
#include <fcntl.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/resource.h>
#include <unistd.h>

#ifdef __cplusplus
extern "C" {
#endif

// Keep the public C ABI discoverable in Release builds with hidden visibility.
#pragma GCC visibility push(default)

// These are borrowed descriptors on input and owned transport duplicates on
// success. The slot and flags are guest state, not native FD flags. Absent
// access bits inherit the native mode; explicit bits can only narrow it.
typedef struct { int fd, slot, flags; } herdr_process_descriptor;

enum { HERDR_PROCESS_DESCRIPTOR_LIMIT = 256, HERDR_PROCESS_DIRECTORY_METADATA_LIMIT = 256 * 1024 };
enum {
    HERDR_PROCESS_READ = 0x100, HERDR_PROCESS_WRITE = 0x200,
    HERDR_PROCESS_ACCESS = HERDR_PROCESS_READ | HERDR_PROCESS_WRITE,
    HERDR_PROCESS_SLOT_FLAGS = FD_CLOEXEC | HERDR_PROCESS_ACCESS
};

static inline int herdr_check_process_descriptor(herdr_process_descriptor entry) {
    if (entry.slot < 0 || (entry.flags & ~HERDR_PROCESS_SLOT_FLAGS)) return EINVAL;
    if (fcntl(entry.fd, F_GETFD) == -1) return errno;
    if (!(entry.flags & HERDR_PROCESS_ACCESS)) return 0;
    int flags = fcntl(entry.fd, F_GETFL);
    if (flags == -1) return errno;
    int mode = flags & O_ACCMODE;
    if (((entry.flags & HERDR_PROCESS_READ) && mode == O_WRONLY) ||
        ((entry.flags & HERDR_PROCESS_WRITE) && mode == O_RDONLY)) return EACCES;
    return 0;
}

static inline int herdr_copy_process_descriptors(const herdr_process_descriptor *source, size_t count,
                                                  herdr_process_descriptor *destination) {
    if (count > HERDR_PROCESS_DESCRIPTOR_LIMIT) return E2BIG;
    for (size_t i = 0; i < count; ++i) {
        if (i && source[i - 1].slot >= source[i].slot) return EINVAL;
        // Check all sources first. A duplicate must not accidentally turn a
        // closed source number in a later entry into a different open file.
        int error = herdr_check_process_descriptor(source[i]);
        if (error) return error;
    }
    int copies[HERDR_PROCESS_DESCRIPTOR_LIMIT];
    for (size_t i = 0; i < count; ++i) {
        copies[i] = fcntl(source[i].fd, F_DUPFD_CLOEXEC, 0);
        if (copies[i] == -1) {
            int error = errno;
            while (i) close(copies[--i]);
            return error;
        }
    }
    for (size_t i = 0; i < count; ++i) {
        destination[i] = source[i];
        destination[i].fd = copies[i];
    }
    return 0;
}

// Serialized guest metadata, never a raw descriptor from a different process.
typedef struct { int32_t slot, flags; } herdr_process_slot;
// Optional trailer after the fixed slot vector: ordered directory records,
// each followed by name_size bytes (UTF-8 including NUL). -1 is an open
// directory with no guest preopen name; the label is never a host pathname.
// A leading {-1,-1} suppresses default preopens but retains default stdio.
// {-1,-2} describes the whole guest table, including any stdio slots. An
// omitted slot is closed, and an empty vector must not create any defaults.
typedef struct { int32_t slot, name_size; } herdr_process_directory_slot;
enum { HERDR_PROCESS_EXACT_PREOPENS = -1, HERDR_PROCESS_EXACT_FDS = -2 };

// command/cwd must be nonempty UTF-8; cwd must be an absolute accessible directory.
// envp is NULL or a NULL-terminated list of UTF-8 key=value overrides, copied before return.
// Dimensions are 1..9999. Returns 0 or positive errno; failure sets outputs to -1/NULL.
// Success transfers the full-duplex fd to the caller; stderr shares stdout.
// Host handles use independent extension processes and socket streams. Each worker
// accepts one native pane. Stock ios_system globals stay private to that process.
// The caller may set O_NONBLOCK on its returned descriptor.
int herdr_pane_spawn(const char *command, const char *cwd, unsigned cols,
                     unsigned rows, const char *const *envp, int *fd_out, void **job_out);

// Options for herdr_pane_spawn_ex. The caller sets size to sizeof(herdr_pane_options).
typedef struct herdr_pane_options {
    size_t size;
    // Nonzero: the command sees a terminal on stdin, stdout and stderr (isatty is true).
    // Zero: it sees plain streams, as when the caller redirects them to a file or a pipe.
    int tty;
    // Nonzero: stderr is a separate stream; its read side is written to stderr_fd.
    int separate_stderr;
    // Output, -1 unless separate_stderr succeeded. The caller owns and closes it. Drain it
    // as well as the main fd; a full unread stderr blocks the command like a full stdout.
    int stderr_fd;
} herdr_pane_options;

// herdr_pane_spawn with options. herdr_pane_spawn is this call with tty = 1 and
// separate_stderr = 0, so its behaviour is unchanged. Returns 0 or positive errno.
int herdr_pane_spawn_ex(const char *command, const char *cwd, unsigned cols, unsigned rows,
                         const char *const *envp, herdr_pane_options *options,
                         int *fd_out, void **job_out);

// Worker-local prepare: validate cwd and streams, then park before guest dispatch
// or ios_fork. The caller owns the handles as for spawn_ex. Commit is idempotent
// even after exit; cancellation or release before commit prevents guest effects.
int herdr_worker_pane_prepare(const char *command, const char *cwd, unsigned cols,
                              unsigned rows, const char *const *envp, herdr_pane_options *options,
                              int *fd_out, void **job_out);
// Exact registered image with copied argument and environment vectors. This
// uses the same parked lifecycle without a shell or PATH lookup.
int herdr_worker_pane_prepare_registered(const char *image, pid_t logical_pid, const char *const *argv, const char *cwd,
                                        int directory_fd, const char *const *envp,
                                        const herdr_process_descriptor *descriptors, size_t count,
                                        int *output, int *error_output, void **job);
// Same parked launch after the XPC adapter validates the optional directory trailer.
int herdr_worker_pane_prepare_registered_with_capabilities(const char *image, pid_t logical_pid, const char *const *argv,
                                        const char *cwd, int directory_fd, const char *const *envp,
                                        const herdr_process_descriptor *descriptors, size_t count,
                                        const void *directory_metadata, size_t metadata_size, int executable_fd,
                                        int *output, int *error_output, void **job);
// The running typed image transfers its initial FD table to its runtime once.
// Descriptors are owned by the consumer on success; ERANGE reports capacity
// without consuming anything. No native host descriptor numbers are replaced.
int herdr_worker_take_process_descriptors(herdr_process_descriptor *output, size_t capacity, size_t *count);
// Atomically transfers the descriptors and optional malloc-owned directory trailer.
// The legacy descriptor-only API refuses annotated tables without consuming them.
// A second take of a whole-table receipt returns EALREADY, not legacy empty.
int herdr_worker_take_process_capabilities(herdr_process_descriptor *output, size_t capacity, size_t *count,
                                            void **metadata, size_t *metadata_size);
// Access the authenticated broker identity from the active typed worker root.
// The worker's Darwin PID and private ios_system wait slot are not exposed here.
pid_t herdr_worker_logical_pid(void);
// Broker process control. Success is a nonnegative result, errors are -errno.
// PID selectors are logical IDs in the caller's authenticated process domain.
enum { HERDR_PROCESS_GETPID, HERDR_PROCESS_GETPPID, HERDR_PROCESS_GETPGID,
       HERDR_PROCESS_SETPGID, HERDR_PROCESS_GETSID, HERDR_PROCESS_SETSID, HERDR_PROCESS_SIGNAL,
       HERDR_PROCESS_UMASK, HERDR_PROCESS_GETPRIORITY, HERDR_PROCESS_SETPRIORITY,
       HERDR_PROCESS_IGNORE_HUP, HERDR_PROCESS_SPAWN_SIGNAL_STATE, HERDR_PROCESS_SIGNAL_POLL,
       HERDR_PROCESS_TTY_GETPGRP = 13, HERDR_PROCESS_TTY_SETPGRP,
       HERDR_PROCESS_WAIT_JOB_EVENT };

// process_tty uses this adapter after resolving a guest fd. The group operations
// return a device identity for the broker, never a Darwin process group.
#define HERDR_TERMIOS_SIZE 44
typedef struct {
    uint32_t iflag, oflag, cflag, lflag;
    uint8_t cc[20];
    uint32_t ispeed, ospeed;
} herdr_terminal_state;
enum { HERDR_TTY_GETATTR, HERDR_TTY_SETATTR, HERDR_TTY_GETPGRP, HERDR_TTY_SETPGRP };
int herdr_terminal_attributes(int fd, int operation, int value, void *attrs, uint32_t *device);
// Attach only the actual app terminal streams, not a guest-selected descriptor.
int herdr_host_attach_terminal(void *scope, int input, int output, int error, int tty);
int herdr_host_stream_terminal(void *scope, int fd, int operation, int value, void *attrs);
int herdr_host_terminal_key(int input, unsigned char key);

// Prepared child settings for WASI. Signal bits use the guest libc numbering.
typedef struct {
    int32_t group_mode; // 0 inherit, 1 setpgid, 2 setsid
    int32_t pgid;
    uint64_t signal_mask, ignored_signals;
} herdr_wasi_spawn_setup;
#define HERDR_PRIORITY_BIAS 20
int herdr_worker_process_control(int operation, pid_t target, int value);
// Success returns a caller-owned, read-only CLOEXEC file descriptor in opened.
int herdr_worker_open_readonly_file(int directory, const char *path, bool follow, int *opened);
int herdr_host_process_control(void *scope, int operation, pid_t target, int value);
// Duplicate the typed root's admitted cwd, not the executor's ambient cwd.
// The caller owns the CLOEXEC result; ESRCH means no active typed root.
int herdr_worker_duplicate_process_cwd(int *directory);
// Take the optional executable once. The caller owns the CLOEXEC fd on
// success; use positioned reads, since the open description may be shared.
// If requested, envp borrows the exact input vector until this image exits.
int herdr_worker_take_process_executable(int *executable, const char *const **envp);
// Native spawn uses the same parked admission, but its stdio belongs to the
// native command rather than a WASI descriptor table.
int herdr_worker_pane_prepare_native(const char *image, pid_t logical_pid, const char *const *argv,
                                    const char *cwd, int directory_fd, const char *const *envp,
                                    const herdr_process_descriptor *streams, size_t count,
                                    int *output, int *error_output, void **job);
// A parked pane owns the validated engine state until its command takes it.
int herdr_worker_pane_hold_indexed_fork(void *job, void *state, void (*release)(void *));
int herdr_worker_take_indexed_fork(void **state, const char *const **envp);
// Worker-side typed client. Inputs are borrowed; *job is owned after prepare.
// Commit returns a logical PID only on success. EINPROGRESS permits retry on
// the same job; never replay a potentially admitted launch as a new request.
// Reap returns 1 with packed status, 0 when running, or negative errno.
// Serialize calls on each job. Release abandons a still-owned child.
int herdr_worker_prepare_registered_child(const char *image, const char *const *argv, int cwd, int executable, const char *const *envp,
    const herdr_process_descriptor *descriptors, size_t count, const void *metadata, size_t size, void **job);
int herdr_worker_commit_registered_child(void *job, pid_t *pid);
int herdr_worker_reap_registered_child(void *job, int *status);
int herdr_worker_peek_registered_child(void *job);
void herdr_worker_release_registered_child(void *job);
// Stage a replacement in the same lease. A zero return tells ios_system to
// relinquish the old command thread. Failed preflight has no guest effects.
int herdr_worker_prepare_exec(const char *image, char *const argv[], char *const envp[]);
// For a runtime that took ownership of the original snapshot. The entries
// describe the complete live extra-FD table (slots >= 3); an empty table is
// valid. The runtime retains its handles. On success it must relinquish the
// old guest, keeping cancellation disabled through the handoff.
int herdr_worker_prepare_exec_with_descriptors(const char *image, char *const argv[], char *const envp[],
                                               const herdr_process_descriptor *descriptors, size_t count);
// The directory trailer and handles are borrowed through the call. Prepare
// validates and stages a private copy; commit drops both metadata and handles
// for FD_CLOEXEC slots. The old table is never consumed by prepare.
int herdr_worker_prepare_exec_with_capabilities(const char *image, char *const argv[], char *const envp[],
                                               const herdr_process_descriptor *descriptors, size_t count,
                                               const void *metadata, size_t metadata_size);
// Before commit, duplicate the actual command streams of an interactive socket pane.
// A non-logical pane succeeds with both outputs set to -1.
int herdr_worker_pane_copy_logical_terminal(void *job, int *input_out, int *output_out);
int herdr_worker_pane_signal_foreground(void *job, int signal);
int herdr_worker_pane_commit(void *job);

// A tracked worker sends one terminal record on a dedicated connected Unix
// datagram socket. The runner consumes the writer descriptor on every path.
typedef struct herdr_pane_completion {
    int result, status, usage_available;
    struct rusage usage;
} herdr_pane_completion;
int herdr_worker_pane_commit_reporting(void *job, int writer);

// Returns 0 running (or parked), 1 exited (writes final command status), or -errno.
// Repeated polling after exit preserves status. Drain the returned fd to EOF independently.
// A cleanup/restore error returns -errno after completion instead of hiding the failure.
int herdr_pane_poll(void *job, int *status_out);
int herdr_pane_poll_usage(void *, int *, struct rusage *, int *);

// These operations return 0 or POSITIVE errno, unlike poll.
// Resize updates the worker command dimensions through ios_setWindowSize.
int herdr_pane_state(void *, char *, size_t, int *);
int herdr_pane_resize(void *job, unsigned cols, unsigned rows);
// Half-close socket stdin while keeping output open. Repeated calls are harmless.
int herdr_pane_close_stdin(void *job);
// Host cancellation terminates the entire worker process. The worker-local
// adapter aborts an uncommitted pane but returns ENOTSUP after startup;
// interrupt targets only its foreground command.
int herdr_pane_cancel(void *job);
// Interrupt a cooked foreground command; ENOTSUP means forward ETX to the TUI/editor.
int herdr_pane_interrupt(void *job);

// Release the host connection and worker process, then drop the caller reference.
// The worker-local adapter retains live runners and their streams through cleanup.
// Caller must invalidate its pointer and release exactly once. No concurrent release
// with another call: serialize calls on each handle.
// Close the returned fd separately.
// The handle is opaque and is NOT an OS pid: never pass it to kill/waitpid/process APIs.
void herdr_pane_release(void *job);

#pragma GCC visibility pop

#ifdef __cplusplus
}
#endif
#endif
