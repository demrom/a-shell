#import <Foundation/Foundation.h>
#include <TargetConditionals.h>
#include <stdatomic.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <poll.h>
#include <signal.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/event.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <util.h>
#include <unistd.h>
#import "ios_system/ios_system.h"
#include "ProcessCapabilities.h"

// Each extension process owns one active native pane.
extern _Atomic int ashell_exec_in_flight;
extern int ashell_owned_command_name(FILE *, char *, size_t);
// Stock explicit-PID setter avoids the libc setenv fallback for the parent PID.
extern int ios_setenv_pid(const char *, const char *, int, int);
extern int ios_fchdir(int);

// Both WASI exec bridges accept PATH placeholders only from the signed
// image. Do not use APPDIR, the guest cwd, or a basename from an arbitrary path.
static const char *wasi_native_exec_image(const char *path) {
    if (!path || !*path) return NULL;
    const char *name = strrchr(path, '/');
    if (name) {
        if (*path != '/' || !*++name) return NULL;
        NSBundle *bundle = NSBundle.mainBundle;
        NSString *file = [[NSString alloc] initWithUTF8String:path];
        NSString *bin = [file stringByDeletingLastPathComponent];
        NSURL *app = bundle.bundleURL;
        if ([app.pathExtension isEqualToString:@"appex"]) {
            app = app.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent;
        }
        if (![bin isEqualToString:[bundle.resourcePath stringByAppendingPathComponent:@"bin"]] &&
            !([app.pathExtension isEqualToString:@"app"] &&
              [bin isEqualToString:[app.path stringByAppendingPathComponent:@"bin"]])) return NULL;
        // Compare the original spelling as well: no dot or redundant components.
        if (![file isEqualToString:[bin stringByAppendingPathComponent:@(name)]]) return NULL;
        struct stat st;
        if (lstat(path, &st) || !S_ISREG(st.st_mode) || st.st_size != 0 || (st.st_mode & 0111)) return NULL;
    } else {
        name = path;
    }
    // "sh" at the typed POSIX boundary is a shell image, not ios_system's
    // command-string adapter. Dispatch Dash without changing any argv element.
    return strcmp(name, "sh") ? name : "dash";
}

typedef enum { PANE_IMMEDIATE, PANE_PARKED, PANE_COMMITTED, PANE_ABORTED } pane_admission;

typedef int (*registered_root_fn)(pid_t *, const char *, char *const *, char *const *);
typedef struct {
    pid_t pid;
    void *ticket;
    void (*decide)(void *, int);
    herdr_process_descriptor *descriptors;
    size_t count;
    void *directory_metadata;
    size_t directory_metadata_size;
    int has_live_table, cwd;
} prepared_exec;

static void close_process_descriptors(herdr_process_descriptor *descriptors, size_t count) {
    for (size_t i = 0; i < count; i++) close(descriptors[i].fd);
    free(descriptors);
}

static void free_launch_vector(char **vector) {
    if (vector) for (size_t i = 0; vector[i]; i++) free(vector[i]);
    free(vector);
}

typedef struct {
    pthread_mutex_t mutex;
    pthread_cond_t ready;
    unsigned refs;
    pane_admission admission;
    int initialized, startup_error, done, status, completion_error;
    struct rusage usage;
    int usage_available;
    int peer_control, input_closed, is_pty, kernel_pty, logical_terminal;
    int completion_writer, directory_fd, executable_fd;
    unsigned char eof_key;
    FILE *streams[3];
    FILE *native_streams[3];
    // Without a tty the session streams differ from the command streams, so stock isatty reports false.
    FILE *session_in, *session_out, *session_err;
    void *registration;
    void *indexed_fork;
    void (*release_indexed_fork)(void *);
    char key[64];
    char *command, *cwd, *previous_cwd;
    char **env, **argv;
    registered_root_fn registered_root;
    herdr_process_descriptor *inherited;
    size_t inherited_count;
    void *directory_metadata;
    size_t directory_metadata_size;
    int inherited_taken;
    bool inherited_complete;
    pid_t logical_pid;
    prepared_exec replacement;
    int exec_preparing;
    unsigned cols, rows;
    struct pane_input_relay *input_relay;
} pane_job;

// One pane owns this process. Dash's optional evaluation hook borrows a fresh
// stdin pipe, while the relay keeps the editor pipe and socket alive.
static _Atomic(pane_job *) foreground_pane;
static pthread_mutex_t descriptor_owner_lock = PTHREAD_MUTEX_INITIALIZER;
static pane_job *descriptor_owner;

#ifndef ASHELL_HOST_PANE
static pane_job *current_typed_image(void) {
    pane_job *job = descriptor_owner;
    return job && ios_getContext() == job->key ? job : NULL;
}

static int take_process_capabilities(herdr_process_descriptor *output, size_t capacity, size_t *count,
                                     void **metadata, size_t *size) {
    if (!count || (!output && capacity)) return EINVAL;
    *count = 0;
    if (metadata) { *metadata = NULL; *size = 0; }
    pthread_mutex_lock(&descriptor_owner_lock);
    pane_job *job = current_typed_image();
    int error = 0;
    if (!job) error = ESRCH;
    else if (job->exec_preparing || job->replacement.ticket) error = EBUSY;
    else if (job->inherited_complete && job->inherited_taken) error = EALREADY;
    else if (job->directory_metadata && !metadata) error = ENOTSUP;
    else {
        *count = job->inherited_count;
        if (capacity < *count) error = ERANGE;
        else {
            if (*count) memcpy(output, job->inherited, *count * sizeof(*output));
            if (job->directory_metadata) {
                *metadata = job->directory_metadata;
                *size = job->directory_metadata_size;
                job->directory_metadata = NULL;
            }
            job->inherited_count = 0;
            job->inherited_taken = 1;
        }
    }
    pthread_mutex_unlock(&descriptor_owner_lock);
    return error;
}

__attribute__((used, visibility("default")))
int herdr_worker_take_process_descriptors(herdr_process_descriptor *output, size_t capacity, size_t *count) {
    return take_process_capabilities(output, capacity, count, NULL, NULL);
}

__attribute__((used, visibility("default")))
int herdr_worker_take_process_capabilities(herdr_process_descriptor *output, size_t capacity, size_t *count,
                                            void **metadata, size_t *metadata_size) {
    if (!metadata || !metadata_size) return EINVAL;
    return take_process_capabilities(output, capacity, count, metadata, metadata_size);
}

__attribute__((used, visibility("default")))
pid_t herdr_worker_logical_pid(void) {
    pthread_mutex_lock(&descriptor_owner_lock);
    pane_job *job = current_typed_image();
    pid_t pid = job ? job->logical_pid : -1;
    pthread_mutex_unlock(&descriptor_owner_lock);
    if (pid < 0) errno = ESRCH;
    return pid;
}

__attribute__((used, visibility("default")))
int herdr_worker_duplicate_process_cwd(int *directory) {
    if (!directory) return EINVAL;
    *directory = -1;
    pthread_mutex_lock(&descriptor_owner_lock);
    pane_job *job = current_typed_image();
    int error = ESRCH;
    if (job) {
        *directory = fcntl(job->directory_fd, F_DUPFD_CLOEXEC, 0);
        error = *directory < 0 ? errno : 0;
    }
    pthread_mutex_unlock(&descriptor_owner_lock);
    return error;
}

int herdr_worker_pane_hold_indexed_fork(void *handle, void *state, void (*release)(void *)) {
    if (!handle || !state || !release) return EINVAL;
    pane_job *job = handle;
    pthread_mutex_lock(&job->mutex);
    int error = job->admission == PANE_PARKED && !job->indexed_fork ? 0 : EBUSY;
    if (!error) {
        job->indexed_fork = state;
        job->release_indexed_fork = release;
    }
    pthread_mutex_unlock(&job->mutex);
    return error;
}

__attribute__((used, visibility("default")))
int herdr_worker_take_indexed_fork(void **state, const char *const **envp) {
    if (!state || !envp) return EINVAL;
    *state = NULL;
    *envp = NULL;
    pthread_mutex_lock(&descriptor_owner_lock);
    pane_job *job = current_typed_image();
    int error = job ? ENOENT : ESRCH;
    if (job && job->indexed_fork) {
        *state = job->indexed_fork;
        *envp = (const char *const *)job->env;
        job->indexed_fork = NULL;
        error = 0;
    }
    pthread_mutex_unlock(&descriptor_owner_lock);
    return error;
}

__attribute__((used, visibility("default")))
int herdr_worker_take_process_executable(int *executable, const char *const **envp) {
    if (!executable) return EINVAL;
    *executable = -1;
    if (envp) *envp = NULL;
    pthread_mutex_lock(&descriptor_owner_lock);
    pane_job *job = current_typed_image();
    int error = ESRCH;
    if (job) {
        if (job->executable_fd < 0) error = ENOENT;
        else {
            *executable = job->executable_fd;
            job->executable_fd = -1;
            if (envp) *envp = (const char *const *)job->env;
            error = 0;
        }
    }
    pthread_mutex_unlock(&descriptor_owner_lock);
    return error;
}

typedef enum { EXEC_INHERIT, EXEC_DESCRIPTORS, EXEC_CAPABILITIES, EXEC_WASI_TO_NATIVE } exec_snapshot;

static int prepare_worker_exec(const char *image, char *const argv[], char *const envp[],
                               const herdr_process_descriptor *descriptors, size_t count,
                               const void *metadata, size_t metadata_size, exec_snapshot snapshot, int cwd) {
    if (count > HERDR_PROCESS_DESCRIPTOR_LIMIT || metadata_size > HERDR_PROCESS_DIRECTORY_METADATA_LIMIT) return E2BIG;
    if (metadata_size && !metadata) return EINVAL;
    bool capable = snapshot == EXEC_CAPABILITIES || snapshot == EXEC_WASI_TO_NATIVE;
    bool complete = capable && herdr_process_table_is_exact(metadata, metadata_size);
    if (count && (!descriptors || (!complete && descriptors[0].slot < 3))) return EINVAL;
    int has_live_table = snapshot != EXEC_INHERIT;
    int (*prepare)(pid_t *, void **, const char *, char *const [], char *const []) =
        dlsym(RTLD_DEFAULT, "ios_prepare_registered_worker_exec");
    int (*prepare_native)(pid_t *, void **, const char *, char *const [], char *const [], const int *, int) =
        snapshot == EXEC_WASI_TO_NATIVE ? dlsym(RTLD_DEFAULT, "ios_prepare_registered_worker_exec_from_wasi") : NULL;
    void (*decide)(void *, int) = dlsym(RTLD_DEFAULT, "ios_decide_registered_worker_exec");
    if (!(snapshot == EXEC_WASI_TO_NATIVE ? prepare_native != NULL : prepare != NULL) || !decide) return ENOTSUP;
    pthread_mutex_lock(&descriptor_owner_lock);
    pane_job *job = current_typed_image();
    int error = 0;
    if (!job) error = ESRCH;
    else if (job->exec_preparing || job->replacement.ticket) error = EBUSY;
    // These exec entry points have no directory metadata argument. Do not
    // let them silently replace a directory-aware table with a lossy one.
    else if ((job->directory_metadata_size && !capable) || job->inherited_taken != has_live_table) error = ENOTSUP;
    // Downgrading a consumed exact table would revive omitted slots as defaults.
    else if (job->inherited_complete && !complete) error = EINVAL;
    else job->exec_preparing = 1;
    pthread_mutex_unlock(&descriptor_owner_lock);
    if (error) return error;
    prepared_exec next = { .decide = decide, .has_live_table = has_live_table, .cwd = -1 };
    if (count) {
        next.descriptors = calloc(count, sizeof(*next.descriptors));
        error = next.descriptors ? herdr_copy_process_descriptors(descriptors, count, next.descriptors) : ENOMEM;
        if (!error) next.count = count;
    }
    if (!error && capable) {
        const herdr_process_directory_slot exact = {-1, -1};
        next.directory_metadata = malloc(metadata_size > sizeof(exact) ? metadata_size : sizeof(exact));
        if (!next.directory_metadata) error = ENOMEM;
        else error = herdr_validate_directory_metadata(next.descriptors, count, metadata, metadata_size, true,
                                                       next.directory_metadata, &next.directory_metadata_size);
        if (!error && !next.directory_metadata_size) {
            // No directory survived. Still suppress synthesizing default preopens.
            memcpy(next.directory_metadata, &exact, sizeof(exact));
            next.directory_metadata_size = sizeof(exact);
        }
    }
    if (!error && prepare_native) {
        int streams[3] = {-1, -1, -1};
        for (size_t i = 0; i < next.count; i++) {
            herdr_process_descriptor *entry = &next.descriptors[i];
            if (entry->slot >= 3 || (entry->flags & FD_CLOEXEC)) continue;
            int required = entry->slot == 0 ? HERDR_PROCESS_READ : HERDR_PROCESS_WRITE;
            if (!(entry->flags & required)) {
                // POSIX allows a write-only open description in slot 0.
                // Do not grant read access if only guest rights restricted it.
                if (entry->slot != 0 || !(entry->flags & HERDR_PROCESS_WRITE)) { error = EBADF; break; }
                int mode = fcntl(entry->fd, F_GETFL);
                if (mode < 0) { error = errno; break; }
                if ((mode & O_ACCMODE) != O_WRONLY) { error = EBADF; break; }
            }
            streams[entry->slot] = entry->fd;
        }
        // The current native command runtime requires three FILE streams.
        if (!error) for (size_t i = 0; i < 3; i++) if (streams[i] < 0) error = ENOTSUP;
        if (!error && (next.cwd = fcntl(cwd, F_DUPFD_CLOEXEC, 0)) < 0) error = errno;
        if (!error) error = prepare_native(&next.pid, &next.ticket, image, argv, envp, streams, next.cwd);
    } else if (!error) error = prepare(&next.pid, &next.ticket, image, argv, envp);
    pthread_mutex_lock(&descriptor_owner_lock);
    if (!error) job->replacement = next;
    job->exec_preparing = 0;
    pthread_mutex_unlock(&descriptor_owner_lock);
    if (error) {
        if (next.cwd >= 0) close(next.cwd);
        close_process_descriptors(next.descriptors, next.count);
        free(next.directory_metadata);
    }
    return error;
}

__attribute__((used, visibility("default")))
int herdr_worker_prepare_exec(const char *image, char *const argv[], char *const envp[]) {
    return prepare_worker_exec(image, argv, envp, NULL, 0, NULL, 0, EXEC_INHERIT, -1);
}

__attribute__((used, visibility("default")))
int herdr_worker_prepare_exec_with_descriptors(const char *image, char *const argv[], char *const envp[],
                                               const herdr_process_descriptor *descriptors, size_t count) {
    return prepare_worker_exec(image, argv, envp, descriptors, count, NULL, 0, EXEC_DESCRIPTORS, -1);
}

__attribute__((used, visibility("default")))
int herdr_worker_prepare_exec_with_capabilities(const char *image, char *const argv[], char *const envp[],
                                               const herdr_process_descriptor *descriptors, size_t count,
                                               const void *metadata, size_t metadata_size) {
    return prepare_worker_exec(image, argv, envp, descriptors, count, metadata, metadata_size, EXEC_CAPABILITIES, -1);
}

__attribute__((used, visibility("default")))
int herdr_worker_prepare_native_exec(const char *image, char *const argv[], char *const envp[],
                                    const herdr_process_descriptor *descriptors, size_t count,
                                    const void *metadata, size_t metadata_size, int cwd) {
    @autoreleasepool {
        const char *name = wasi_native_exec_image(image);
        if (!name) return ENOENT;
        return prepare_worker_exec(name, argv, envp, descriptors, count, metadata, metadata_size, EXEC_WASI_TO_NATIVE, cwd);
    }
}
#endif
// Dash publishes the synthetic child PID before dispatch and restores its
// parent's PID after waiting. lastThreadId instead names the first descendant,
// which can be a shell blocked in ios_waitpid rather than the running command.
// Keep native termios (which uses unsigned long on Darwin) off the guest wire.
_Static_assert(sizeof(herdr_terminal_state) == HERDR_TERMIOS_SIZE && NCCS == 20, "termios wire layout");

__attribute__((used, visibility("default")))
int herdr_terminal_attributes(int fd, int operation, int value, void *attrs, uint32_t *device) {
    struct stat info;
    if (fstat(fd, &info) != 0) return -errno;
    if (!S_ISCHR(info.st_mode)) return -ENOTTY;
    struct termios native;
    if (tcgetattr(fd, &native) != 0) {
        // Non-terminal character devices can refuse TIOCGETA with a driver-
        // specific error (e.g. the Simulator's /dev/null). Do not expose them
        // as terminals or leak a driver errno through the POSIX guest API.
        int error = errno;
        return error == EINTR || error == EBADF ? -error : -ENOTTY;
    }
    switch (operation) {
        case HERDR_TTY_GETATTR: {
            if (!attrs) return -EFAULT;
            herdr_terminal_state result = {
                .iflag = native.c_iflag, .oflag = native.c_oflag,
                .cflag = native.c_cflag, .lflag = native.c_lflag,
                .ispeed = cfgetispeed(&native), .ospeed = cfgetospeed(&native),
            };
            memcpy(result.cc, native.c_cc, sizeof(result.cc));
            memcpy(attrs, &result, sizeof(result));
            return 0;
        }
        case HERDR_TTY_SETATTR: {
            if (!attrs) return -EFAULT;
            if (value != TCSANOW && value != TCSADRAIN && value != TCSAFLUSH) return -EINVAL;
            herdr_terminal_state input;
            memcpy(&input, attrs, sizeof(input));
            // The kernel does not know our logical groups; do not change its
            // signal generation or background-output stopping policy.
            if ((native.c_lflag ^ input.lflag) & (ISIG | TOSTOP)) return -ENOTSUP;
            native.c_iflag = input.iflag;
            native.c_oflag = input.oflag;
            native.c_cflag = input.cflag;
            native.c_lflag = input.lflag;
            memcpy(native.c_cc, input.cc, sizeof(input.cc));
            if (cfsetispeed(&native, input.ispeed) || cfsetospeed(&native, input.ospeed)) return -errno;
            return tcsetattr(fd, value, &native) == 0 ? 0 : -errno;
        }
        case HERDR_TTY_GETPGRP:
        case HERDR_TTY_SETPGRP:
            if (!device) return -EFAULT;
            *device = (uint32_t)info.st_rdev;
            return 0;
        default: return -EINVAL;
    }
}

static _Atomic int foreground_command_pid;

__attribute__((used, visibility("default"))) int herdr_pane_exchange_foreground_pid(int pid) {
    pane_job *job = atomic_load(&foreground_pane);
    if (!job || ios_getContext() != job->key) return 0;
    return atomic_exchange(&foreground_command_pid, pid);
}

typedef struct {
    unsigned char bytes[262144];
    size_t length;
} input_queue;

typedef struct command_input {
    FILE *reader;
    pane_job *job;
    int writer;
    void *registration;
    struct pane_input_relay *relay;
} command_input;

typedef struct pane_input_relay {
    pthread_mutex_t mutex;
    pthread_cond_t changed;
    pthread_t thread;
    int socket, editor_reader, editor_writer, wake[2], editor_events;
    int running, stop, error, input_eof, command_eof;
    int request, request_done, request_error;
    command_input *command, *requested_command;
    input_queue editor_queue, command_queue;
    int (*interactive)(void);
} pane_input_relay;

enum { INPUT_BEGIN = 1, INPUT_END, INPUT_RETIRE };

static int append_input(input_queue *queue, const void *bytes, size_t length) {
    if (length > sizeof(queue->bytes) - queue->length) return EOVERFLOW;
    memcpy(queue->bytes + queue->length, bytes, length);
    queue->length += length;
    return 0;
}

static int drain_input(int fd, input_queue *queue) {
    unsigned char bytes[4096];
    struct pollfd available = {.fd = fd, .events = POLLIN};
    for (;;) {
        int count = poll(&available, 1, 0);
        if (count < 0) { if (errno == EINTR) continue; return errno; }
        if (!count) return 0;
        ssize_t length = read(fd, bytes, sizeof(bytes));
        if (length < 0) { if (errno == EINTR) continue; return errno; }
        if (!length) return 0;
        int error = append_input(queue, bytes, (size_t)length);
        if (error) return error;
    }
}

static void close_input_writer(int *writer) {
    if (*writer >= 0) close(*writer);
    *writer = -1;
}

static int flush_input(int fd, input_queue *queue) {
    ssize_t count = write(fd, queue->bytes, queue->length);
    if (count < 0) return errno == EINTR || errno == EAGAIN ? 0 : errno;
    if (count) {
        queue->length -= (size_t)count;
        memmove(queue->bytes, queue->bytes + count, queue->length);
    }
    return 0;
}

static int route_input(pane_input_relay *relay, const unsigned char *bytes, size_t length) {
    for (size_t i = 0; i < length; i++) {
        unsigned char byte = bytes[i];
        int foreground = relay->command && !relay->command_eof;
        int raw = foreground && relay->interactive && relay->interactive();
        if (foreground && !raw && byte == 4) {
            relay->command_eof = 1;
            continue;
        }
        if (foreground && !raw && byte == '\r') byte = '\n';
        int error = append_input(foreground ? &relay->command_queue :
            &relay->editor_queue, &byte, 1);
        if (error) return error;
    }
    return 0;
}

static int change_input(pane_input_relay *relay) {
    command_input *command = relay->requested_command;
    if (relay->request == INPUT_BEGIN) {
        if (relay->command) return EBUSY;
        // Bytes already forwarded to libedit belong to the next foreground
        // reader once its command line has been consumed. Preserve their order.
        input_queue *typeahead = calloc(1, sizeof(*typeahead));
        if (!typeahead) return ENOMEM;
        int error = drain_input(relay->editor_reader, typeahead);
        if (!error) error = append_input(typeahead,
            relay->editor_queue.bytes, relay->editor_queue.length);
        if (!error) {
            relay->editor_queue.length = 0;
            relay->command = command;
            relay->command_eof = 0;
            error = route_input(relay, typeahead->bytes, typeahead->length);
        }
        free(typeahead);
        if (error) return error;
    } else if (relay->request == INPUT_END) {
        if (relay->command != command) return EINVAL;
        close_input_writer(&command->writer);
        relay->command_eof = 1;
    } else if (relay->request == INPUT_RETIRE) {
        if (relay->command != command) return EINVAL;
        input_queue *remaining = calloc(1, sizeof(*remaining));
        if (!remaining) return ENOMEM;
        // No borrower remains at this point. Unconsumed typeahead goes back to
        // the editor before bytes typed after Ctrl-D; it must not be discarded.
        int error = drain_input(fileno(command->reader), remaining);
        if (!error) error = append_input(remaining,
            relay->command_queue.bytes, relay->command_queue.length);
        if (!error) error = append_input(remaining,
            relay->editor_queue.bytes, relay->editor_queue.length);
        if (!error) relay->editor_queue = *remaining;
        free(remaining);
        if (error) return error;
        relay->command_queue.length = 0;
        relay->command = NULL;
    }
    return 0;
}

static void *relay_input(void *cookie) {
    pane_input_relay *relay = cookie;
    pthread_mutex_lock(&relay->mutex);
    while (!relay->stop && !relay->error) {
        if (relay->request) {
            relay->request_error = change_input(relay);
            relay->request = 0;
            relay->request_done = 1;
            pthread_cond_broadcast(&relay->changed);
            if (relay->request_error) { relay->error = relay->request_error; break; }
        }
        if (relay->command && (relay->command_eof || relay->input_eof) &&
            !relay->command_queue.length)
            close_input_writer(&relay->command->writer);
        // A command lease can return typeahead, including bytes already in the
        // editor pipe. Deliver EOF only after both places have drained.
        int drain_editor = 0;
        if (relay->input_eof && !relay->command && !relay->editor_queue.length &&
            relay->editor_writer >= 0) {
            struct pollfd pending = {.fd = relay->editor_reader, .events = POLLIN};
            int available = poll(&pending, 1, 0);
            if (available < 0 && errno != EINTR) { relay->error = errno; break; }
            if (pending.revents & (POLLERR | POLLNVAL)) { relay->error = EIO; break; }
            if (!available) close_input_writer(&relay->editor_writer);
            else drain_editor = 1;
        }
        // Backpressure bounds queued input. Each pipe also has its kernel
        // buffer; transition queues have room to drain that existing typeahead.
        int can_read = !relay->input_eof && relay->editor_queue.length < 61440 &&
            relay->command_queue.length < 61440;
        struct pollfd fds[4] = {
            {.fd = can_read ? relay->socket : -1, .events = POLLIN},
            {.fd = relay->wake[0], .events = POLLIN},
            {.fd = !relay->command && relay->editor_queue.length ? relay->editor_writer : -1, .events = POLLOUT},
            {.fd = relay->command && relay->command_queue.length ? relay->command->writer : -1,
             .events = POLLOUT}
        };
        pthread_mutex_unlock(&relay->mutex);
        // Pipe readers do not wake this relay when they drain its final bytes.
        int result = poll(fds, 4, drain_editor ? 100 : -1);
        int poll_error = errno;
        pthread_mutex_lock(&relay->mutex);
        if (result < 0) {
            if (poll_error == EINTR) continue;
            relay->error = poll_error;
            break;
        }
        if (fds[1].revents) {
            unsigned char wake;
            (void)read(relay->wake[0], &wake, 1);
            continue; // Apply the requested boundary before consuming more input.
        }
        if (fds[2].revents && relay->editor_queue.length)
            relay->error = flush_input(relay->editor_writer, &relay->editor_queue);
        if (!relay->error && fds[3].revents && relay->command_queue.length)
            relay->error = flush_input(relay->command->writer, &relay->command_queue);
        if (!relay->error && fds[0].revents) {
            unsigned char bytes[4096];
            ssize_t length = read(relay->socket, bytes, sizeof(bytes));
            if (length < 0) {
                if (errno != EINTR && errno != EAGAIN) relay->error = errno;
            } else if (!length) {
                relay->input_eof = 1;
            } else {
                relay->error = route_input(relay, bytes, (size_t)length);
            }
        }
    }
    close_input_writer(&relay->editor_writer);
    if (relay->command) close_input_writer(&relay->command->writer);
    relay->running = 0;
    pthread_cond_broadcast(&relay->changed);
    pthread_mutex_unlock(&relay->mutex);
    return NULL;
}

static int request_input(pane_input_relay *relay, int request, command_input *command) {
    pthread_mutex_lock(&relay->mutex);
    int error = relay->running ? 0 : relay->error ? relay->error : EPIPE;
    if (!error) {
        relay->request = request;
        relay->requested_command = command;
        relay->request_done = 0;
        unsigned char wake = 1;
        ssize_t count;
        do { count = write(relay->wake[1], &wake, 1); } while (count < 0 && errno == EINTR);
        if (count != 1) error = errno ? errno : EIO;
        while (!error && !relay->request_done && relay->running)
            pthread_cond_wait(&relay->changed, &relay->mutex);
        if (!error) error = relay->request_done ? relay->request_error : relay->error ? relay->error : EPIPE;
    }
    pthread_mutex_unlock(&relay->mutex);
    return error;
}

static void baseline_streams(pane_job *job, FILE *input) {
    ios_setStreams(job->session_in ? job->session_in : input,
                   job->session_out ? job->session_out : job->streams[1],
                   job->session_err ? job->session_err : job->streams[2]);
}

static int stop_input_relay(pane_job *job) {
    pane_input_relay *relay = job->input_relay;
    if (!relay) return 0;
    pthread_mutex_lock(&relay->mutex);
    relay->stop = 1;
    unsigned char wake = 1;
    (void)write(relay->wake[1], &wake, 1);
    pthread_mutex_unlock(&relay->mutex);
    pthread_join(relay->thread, NULL);
    int error = relay->error;
    // pthread_cancel can bypass Dash's shell-exception handler. The outer
    // runner has already waited for the root tree; retire any abandoned lease
    // only after every registered stdin borrower has completed cleanup.
    if (relay->command) {
        command_input *command = relay->command;
        ashell_wait_owned_streams(command->registration);
        baseline_streams(job, job->streams[0]);
        ios_settty(job->streams[0]);
        ashell_unregister_owned_streams(&command->registration);
        if (fclose(command->reader) && !error) error = errno;
        free(command);
        relay->command = NULL;
    }
    close(relay->socket);
    close(relay->editor_reader);
    close(relay->wake[0]);
    close(relay->wake[1]);
    close(relay->editor_events);
    pthread_cond_destroy(&relay->changed);
    pthread_mutex_destroy(&relay->mutex);
    free(relay);
    job->input_relay = NULL;
    return error;
}

static int prepare_input_relay(pane_job *job) {
    int input[2], wake[2];
    if (pipe(input)) return errno;
    if (pipe(wake)) { int error = errno; close(input[0]); close(input[1]); return error; }
    FILE *reader = fdopen(input[0], "r");
    if (!reader) { int error = errno; close(input[0]); close(input[1]); close(wake[0]); close(wake[1]); return error; }
    pane_input_relay *relay = calloc(1, sizeof(*relay));
    if (!relay) { fclose(reader); close(input[1]); close(wake[0]); close(wake[1]); return ENOMEM; }
    relay->socket = dup(fileno(job->streams[0]));
    relay->editor_reader = dup(input[0]);
    relay->editor_writer = input[1];
    relay->wake[0] = wake[0]; relay->wake[1] = wake[1];
    relay->editor_events = kqueue();
    relay->interactive = dlsym(RTLD_DEFAULT, "storeInteractive");
    int error = relay->socket < 0 || relay->editor_reader < 0 || relay->editor_events < 0 ? errno : 0;
    if (!error && setvbuf(reader, NULL, _IONBF, 0)) error = EIO;
    int descriptors[] = {relay->socket, input[0], input[1], relay->editor_reader, wake[0], wake[1], relay->editor_events};
    for (unsigned i = 0; !error && i < sizeof(descriptors) / sizeof(descriptors[0]); i++)
        if (fcntl(descriptors[i], F_SETFD, FD_CLOEXEC)) error = errno;
    if (!error && (fcntl(input[1], F_SETFL, O_NONBLOCK) ||
        fcntl(input[1], F_SETNOSIGPIPE, 1))) error = errno;
    if (!error) {
        struct kevent events[2];
        EV_SET(&events[0], input[0], EVFILT_READ, EV_ADD, 0, 0, NULL);
        EV_SET(&events[1], 1, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, NULL);
        if (kevent(relay->editor_events, events, 2, NULL, 0, NULL)) error = errno;
    }
    int mutex_ready = 0, condition_ready = 0;
    if (!error) { error = pthread_mutex_init(&relay->mutex, NULL); mutex_ready = !error; }
    if (!error) { error = pthread_cond_init(&relay->changed, NULL); condition_ready = !error; }
    if (!error) {
        relay->running = 1;
        error = pthread_create(&relay->thread, NULL, relay_input, relay);
    }
    if (error) {
        if (condition_ready) pthread_cond_destroy(&relay->changed);
        if (mutex_ready) pthread_mutex_destroy(&relay->mutex);
        if (relay->socket >= 0) close(relay->socket);
        if (relay->editor_reader >= 0) close(relay->editor_reader);
        if (relay->editor_events >= 0) close(relay->editor_events);
        fclose(reader); close(input[1]); close(wake[0]); close(wake[1]); free(relay);
        return error;
    }
    fclose(job->streams[0]);
    job->streams[0] = reader;
    job->input_relay = relay;
    return 0;
}

// Wait on the editor's real input and resize event without changing process
// signal handlers or inserting synthetic keys into the command stream.
// Return 0 for an unrelated reader, 1 for input, 2 for resize, or -errno.
__attribute__((used, visibility("default"))) int herdr_pane_wait_editor_input(FILE *input) {
    pane_job *job = atomic_load(&foreground_pane);
    if (!job || !job->input_relay || input != job->streams[0]) return 0;
    struct kevent event;
    int count;
    do {
        count = kevent(job->input_relay->editor_events, NULL, 0, &event, 1, NULL);
    } while (count < 0 && errno == EINTR);
    if (count < 0) return -errno;
    if (event.flags & EV_ERROR) return -(int)event.data;
    return event.filter == EVFILT_USER ? 2 : 1;
}

__attribute__((used, visibility("default"))) int herdr_pane_begin_foreground_input(FILE **input, void **token) {
    if (!input || !token || *token) return EINVAL;
    pane_job *job = atomic_load(&foreground_pane);
    if (!job || !job->input_relay || *input != job->streams[0]) return 0;
    // Neither a condition wait nor cancellation during allocation may strand
    // the relay mutex or an unregistered pipe. The relay owns the lease before
    // cancellation is restored, so outer cleanup can recover it.
    int cancellation;
    int error = pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &cancellation);
    if (error) return error;
    int descriptors[2];
    if (pipe(descriptors)) {
        error = errno;
        pthread_setcancelstate(cancellation, NULL);
        return error;
    }
    command_input *command = calloc(1, sizeof(*command));
    if (!command) {
        close(descriptors[0]); close(descriptors[1]);
        pthread_setcancelstate(cancellation, NULL);
        return ENOMEM;
    }
    command->writer = descriptors[1];
    command->reader = fdopen(descriptors[0], "r");
    command->job = job;
    command->relay = job->input_relay;
    error = command->reader ? 0 : errno;
    if (!error && (fcntl(descriptors[0], F_SETFD, FD_CLOEXEC) ||
        fcntl(descriptors[1], F_SETFD, FD_CLOEXEC) ||
        fcntl(descriptors[1], F_SETFL, O_NONBLOCK) ||
        fcntl(descriptors[1], F_SETNOSIGPIPE, 1))) error = errno;
    if (!error && setvbuf(command->reader, NULL, _IONBF, 0)) error = EIO;
    if (!error) error = ashell_register_command_input(command->reader, &command->registration);
    int (*command_terminal)(int, bool) = job->logical_terminal ? dlsym(RTLD_DEFAULT, "herdr_worker_command_terminal") : NULL;
    bool terminal_attached = false;
    if (!error && command_terminal) {
        error = command_terminal(descriptors[0], true);
        terminal_attached = !error;
    }
    if (!error) error = request_input(command->relay, INPUT_BEGIN, command);
    if (error) {
        if (terminal_attached) command_terminal(descriptors[0], false);
        pthread_mutex_lock(&command->relay->mutex);
        if (!command->relay->running && command->relay->command == command)
            command->relay->command = NULL;
        pthread_mutex_unlock(&command->relay->mutex);
        ashell_unregister_owned_streams(&command->registration);
        if (command->reader) fclose(command->reader); else close(descriptors[0]);
        close(command->writer); free(command);
        pthread_setcancelstate(cancellation, NULL);
        return error;
    }
    *input = command->reader;
    *token = command;
    // Stock tty detection compares command streams against the session streams.
    // Keep baseline outputs so explicit redirects remain non-terminal streams.
    baseline_streams(job, command->reader);
    // Stock ios_opentty borrowers must receive this command's input as well.
    ios_settty(command->reader);
    pthread_setcancelstate(cancellation, NULL);
    return 0;
}

__attribute__((used, visibility("default"))) int herdr_pane_end_foreground_input(void *token) {
    command_input *command = token;
    if (!command) return EINVAL;
    int cancellation;
    int error = pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &cancellation);
    if (error) return error;
    error = request_input(command->relay, INPUT_END, command);
    // Closing this command's writer unblocks cooked readers without touching
    // Dash. Borrow counts include asynchronous children through their cleanup.
    ashell_wait_owned_streams(command->registration);
    pane_job *job = command->job;
    int (*command_terminal)(int, bool) = job->logical_terminal ? dlsym(RTLD_DEFAULT, "herdr_worker_command_terminal") : NULL;
    if (command_terminal) {
        int detached = command_terminal(fileno(command->reader), false);
        if (!error) error = detached;
    }
    baseline_streams(job, job->streams[0]);
    ios_settty(job->streams[0]);
    int retired = request_input(command->relay, INPUT_RETIRE, command);
    if (!error) error = retired;
    pthread_mutex_lock(&command->relay->mutex);
    if (!command->relay->running && command->relay->command == command)
        command->relay->command = NULL;
    pthread_mutex_unlock(&command->relay->mutex);
    ashell_unregister_owned_streams(&command->registration);
    if (fclose(command->reader) && !error) error = errno;
    free(command);
    pthread_setcancelstate(cancellation, NULL);
    return error;
}

static void drop_reference(pane_job *job) {
    pthread_mutex_lock(&job->mutex);
    int destroy = --job->refs == 0;
    pthread_mutex_unlock(&job->mutex);
    if (!destroy) return;
    if (job->peer_control >= 0) close(job->peer_control);
    if (job->completion_writer >= 0) close(job->completion_writer);
    free_launch_vector(job->env);
    free_launch_vector(job->argv);
    free(job->command);
    if (job->directory_fd >= 0) close(job->directory_fd);
    if (job->executable_fd >= 0) close(job->executable_fd);
    if (job->indexed_fork) job->release_indexed_fork(job->indexed_fork);
    close_process_descriptors(job->inherited, job->inherited_count);
    free(job->directory_metadata);
    free(job->cwd);
    free(job->previous_cwd);
    pthread_cond_destroy(&job->ready);
    pthread_mutex_destroy(&job->mutex);
    free(job);
}

static int close_streams(pane_job *job) {
    int error = stop_input_relay(job);
    ashell_unregister_owned_streams(&job->registration);
    for (int i = 0; i < 3; i++) {
        if (job->streams[i] && fclose(job->streams[i]) && !error) error = errno;
        if (job->native_streams[i] && fclose(job->native_streams[i]) && !error) error = errno;
        job->streams[i] = job->native_streams[i] = NULL;
    }
    FILE **session[3] = {&job->session_in, &job->session_out, &job->session_err};
    for (int i = 0; i < 3; i++) {
        if (*session[i] && fclose(*session[i]) && !error) error = errno;
        *session[i] = NULL;
    }
    return error;
}

static int socket_options(int fd) {
    int one = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one))) return errno;
    if (fcntl(fd, F_SETFD, FD_CLOEXEC)) return errno;
    return 0;
}

static int run_registered_images(pane_job *job) {
    pid_t pid = -1;
    int error = job->registered_root(&pid, job->command, job->argv, job->env);
    while (!error) {
        int status;
        if (ios_full_waitpid(pid, &status, 0) != pid) error = errno ?: ECHILD;
        else if (!WIFEXITED(status)) error = EPROTO;
        else job->status = WEXITSTATUS(status);
        ios_releaseThreadId(pid);
        pthread_mutex_lock(&descriptor_owner_lock);
        prepared_exec next = job->replacement;
        job->replacement = (prepared_exec){0};
        if (next.ticket && !error) {
            if (job->executable_fd >= 0) {
                close(job->executable_fd);
                job->executable_fd = -1;
            }
            if (next.has_live_table) {
                close_process_descriptors(job->inherited, job->inherited_count);
                job->inherited = next.descriptors;
                job->inherited_count = next.count;
                job->inherited_taken = 0;
                free(job->directory_metadata);
                job->directory_metadata = next.directory_metadata;
                job->directory_metadata_size = next.directory_metadata_size;
                job->inherited_complete = herdr_process_table_is_exact(next.directory_metadata, next.directory_metadata_size);
                next.descriptors = NULL;
                next.count = 0;
                next.directory_metadata = NULL;
            }
            size_t keep = 0;
            for (size_t i = 0; i < job->inherited_count; i++) {
                herdr_process_descriptor entry = job->inherited[i];
                if (entry.flags & FD_CLOEXEC) close(entry.fd);
                else job->inherited[keep++] = entry;
            }
            job->inherited_count = keep;
        }
        pthread_mutex_unlock(&descriptor_owner_lock);
        // Intermediate runtime PIDs never publish a completion. The worker
        // stays in its original lease and reports only the last image's exit.
        if (!next.ticket) break;
        close_process_descriptors(next.descriptors, next.count);
        free(next.directory_metadata);
        if (next.cwd >= 0) {
            // No guest image is running while the worker enters the exact cwd.
            if (!error && ios_fchdir(next.cwd)) error = errno ?: EIO;
            close(next.cwd);
        }
        next.decide(next.ticket, !error);
        pid = next.pid;
        if (error) {
            ios_full_waitpid(pid, NULL, 0);
            ios_releaseThreadId(pid);
        }
    }
    ashell_wait_owned_streams(job->registration);
    return error;
}

static void *run_pane(void *cookie) {
    pane_job *job = cookie;
    @autoreleasepool {
        NSLog(@"Herdr pane lifecycle: start key=%s cols=%u rows=%u", job->key, job->cols, job->rows);
        // This runner is new: no parent session or TLS streams are switched or overwritten.
        ios_switchSession(job->key);
        ios_setContext(job->key);
        baseline_streams(job, job->streams[0]);
        ios_settty(job->streams[0]);
        thread_stdin = job->streams[0];
        thread_stdout = job->streams[1];
        thread_stderr = job->streams[2];
        thread_context = job->key;
        char observed[PATH_MAX];
        int error = 0;
        // ExtensionKit starts the service with SIGHUP blocked. The logical
        // terminal's interactive command should not inherit that service mask.
        // Registered commands still use their explicit POSIX spawn setup.
        if (job->logical_terminal) {
            sigset_t hangup;
            sigemptyset(&hangup);
            sigaddset(&hangup, SIGHUP);
            error = pthread_sigmask(SIG_UNBLOCK, &hangup, NULL);
        }
        struct stat wanted, actual;
        if (!error && job->directory_fd >= 0) {
            // Match the open directory, not whatever a path now names.
            if (ios_fchdir(job->directory_fd) || fstat(job->directory_fd, &wanted)) error = errno ?: EIO;
        } else if (!error) {
            ios_setDirectoryURL([NSURL fileURLWithPath:@(job->cwd) isDirectory:YES]);
            // The legacy setter has no error return; verify its actual cwd.
            if (stat(job->cwd, &wanted)) error = errno;
        }
        if (!error && stat(".", &actual)) error = errno;
        if (!error && (wanted.st_dev != actual.st_dev || wanted.st_ino != actual.st_ino)) error = EACCES;
        pid_t pid = -1;
        if (!error) {
            ios_setWindowSize((int)job->cols, (int)job->rows, job->key);
            pthread_mutex_lock(&job->mutex);
            if (job->admission == PANE_PARKED) {
                job->initialized = 1;
                pthread_cond_broadcast(&job->ready);
                // ios_fork holds the runtime PID mutex until command registration.
                // Park before that allocation, so abort never strands a PID or lock.
                while (job->admission == PANE_PARKED) pthread_cond_wait(&job->ready, &job->mutex);
                if (job->admission == PANE_ABORTED) error = ECANCELED;
            }
            pthread_mutex_unlock(&job->mutex);
        }
        if (!error && job->registered_root) {
            pthread_mutex_lock(&descriptor_owner_lock);
            descriptor_owner = job;
            pthread_mutex_unlock(&descriptor_owner_lock);
            atomic_store(&foreground_pane, job);
            if (job->native_streams[0]) {
                thread_stdin = job->native_streams[0];
                thread_stdout = job->native_streams[1];
                thread_stderr = job->native_streams[2];
            }
            error = run_registered_images(job);
            atomic_store(&foreground_pane, NULL);
            pthread_mutex_lock(&descriptor_owner_lock);
            descriptor_owner = NULL;
            pthread_mutex_unlock(&descriptor_owner_lock);
        }
        if (!error && !job->registered_root) {
            pid = ios_fork();
            if (pid < 0) error = errno;
        }
        if (!error && !job->registered_root) {
            // ios_fork allocates a private environment and holds stock pid_mtx until
            // command registration. Do not abort between allocation and ios_system.
            for (size_t i = 0; job->env && job->env[i]; i++) {
                char *equals = strchr(job->env[i], '=');
                *equals = 0;
                if (ios_setenv_pid(job->env[i], equals + 1, 1, pid)) error = EINVAL;
                *equals = '=';
            }
#ifndef ASHELL_HOST_PANE
            // Identify this worker's root by its reserved command PID. Setup
            // calls cannot consume it, and nested children have different PIDs.
            char root_pid[32];
            snprintf(root_pid, sizeof(root_pid), "%d", pid);
            if (ios_setenv_pid("ASHELL_WORKER_ROOT_PID", root_pid, 1, pid)) error = EINVAL;
            if (setenv("ASHELL_WORKER_ROOT_PID", root_pid, 1)) error = errno;
#endif
            pthread_mutex_lock(&job->mutex);
            job->initialized = 1;
            pthread_cond_signal(&job->ready);
            pthread_mutex_unlock(&job->mutex);
            NSLog(@"Herdr pane lifecycle: ready key=%s pid=%d pty=%d", job->key, pid, job->is_pty);
            atomic_store(&foreground_pane, job);
            ios_system(job->command);
            // ios_system may return before detached children finish when the app sets
            // joinMainThread=false. Stock wait understands allocated-but-not-started IDs.
            ios_waitpid(pid);
            ashell_wait_owned_streams(job->registration);
            atomic_store(&foreground_pane, NULL);
            job->status = ios_getCommandStatus();
            ios_releaseThreadId(pid);
        }
        for (size_t i = 0; i < job->inherited_count; i++) close(job->inherited[i].fd);
        job->inherited_count = 0;
        pthread_mutex_lock(&job->mutex);
        int stream_error = close_streams(job);
        if (!error) error = stream_error;
        // Restore the extension process cwd before publishing completion.
        ios_setDirectoryURL([NSURL fileURLWithPath:@(job->previous_cwd) isDirectory:YES]);
        struct stat before, restored;
        if (!getcwd(observed, sizeof(observed))) {
            if (!error) error = errno;
        } else if (stat(job->previous_cwd, &before) || stat(observed, &restored)) {
            if (!error) error = errno;
        } else if (before.st_dev != restored.st_dev || before.st_ino != restored.st_ino) {
            if (!error) error = EIO;
        }
        // Stock ios_closeSession removes its dictionary entry, but does not free stock
        // session allocations. Do not invent a private layout/free across the framework ABI.
        ios_closeSession(job->key);
        job->startup_error = job->initialized ? 0 : error;
        job->completion_error = error;
        job->initialized = 1;
        job->usage_available = getrusage(RUSAGE_SELF, &job->usage) == 0;
        if (job->completion_writer >= 0) {
            herdr_pane_completion record = {0};
            record.result = error ? -error : 1;
            record.status = job->status;
            record.usage_available = job->usage_available;
            if (record.usage_available) record.usage = job->usage;
            // A single nonblocking datagram, independent of both pane streams.
            // Failure leaves the existing live XPC poll available to the host.
            ssize_t sent;
            do { sent = send(job->completion_writer, &record, sizeof(record), MSG_DONTWAIT); } while (sent < 0 && errno == EINTR);
            close(job->completion_writer);
            job->completion_writer = -1;
        }
        job->done = 1;
        NSLog(@"Herdr pane lifecycle: exit key=%s status=%d error=%d", job->key, job->status, error);
        // Close the retained peer before announcing exit so output EOF is observable.
        if (job->peer_control >= 0) close(job->peer_control);
        job->peer_control = -1;
        atomic_store(&ashell_exec_in_flight, 0);
        pthread_cond_signal(&job->ready);
        pthread_mutex_unlock(&job->mutex);
    }
    drop_reference(job);
    return NULL;
}

int herdr_pane_spawn(const char *command, const char *cwd, unsigned cols,
                     unsigned rows, const char *const *envp, int *fd_out, void **job_out) {
    herdr_pane_options options = {.size = sizeof(options), .tty = 1};
    return herdr_pane_spawn_ex(command, cwd, cols, rows, envp, &options, fd_out, job_out);
}

static int create_pane(const char *command, const char *cwd, unsigned cols, unsigned rows,
                       const char *const *envp, herdr_pane_options *options, pane_admission admission,
                       const char *const *argv, int cwd_fd, pid_t logical_pid, const herdr_process_descriptor *descriptors,
                       size_t descriptor_count, const void *directory_metadata, size_t metadata_size, int executable_fd,
                       bool native, int *fd_out, void **job_out) {
    if (fd_out) *fd_out = -1;
    if (job_out) *job_out = NULL;
    if (!options || options->size < sizeof(*options)) return EINVAL;
    options->stderr_fd = -1;
    if (descriptor_count > HERDR_PROCESS_DESCRIPTOR_LIMIT || metadata_size > HERDR_PROCESS_DIRECTORY_METADATA_LIMIT) return E2BIG;
    if ((descriptor_count && (!argv || !descriptors)) || (metadata_size && (!argv || !directory_metadata))) return EINVAL;
    if (executable_fd != -1) {
        if (!argv) return EINVAL;
        int error = herdr_check_process_executable(executable_fd);
        if (error) return error;
    }
    int peer_err = -1, err_child = -1;
    if (!fd_out || !job_out || !command || !*command || !cwd || cwd[0] != '/' ||
        !cols || cols > 9999 || !rows || rows > 9999) return EINVAL;
    @autoreleasepool {
        if (![@(command) length] || ![@(cwd) length]) return EILSEQ;
        if (strlen(cwd) >= PATH_MAX) return ENAMETOOLONG;
        struct stat directory;
        if (cwd_fd >= 0 ? fstat(cwd_fd, &directory) : stat(cwd, &directory)) return errno;
        if (!S_ISDIR(directory.st_mode)) return ENOTDIR;
        if (cwd_fd < 0 && access(cwd, R_OK | X_OK)) return errno;
        size_t env_count = 0;
        if (envp) for (; envp[env_count]; env_count++) {
            const char *equals = strchr(envp[env_count], '=');
            if (!equals || equals == envp[env_count]) return EINVAL;
            if (![@(envp[env_count]) length]) return EILSEQ;
        }
        registered_root_fn registered_root = NULL;
        size_t arg_count = 0;
        if (argv) {
            if (!argv[0]) return EINVAL;
            for (; argv[arg_count]; arg_count++) {}
            int (*check)(const char *) = dlsym(RTLD_DEFAULT, native ? "ios_check_registered_spawn_image" : "ios_check_registered_worker_image");
            registered_root = dlsym(RTLD_DEFAULT, "ios_spawn_registered_worker_root");
            if (!check || !registered_root) return ENOTSUP;
            int error = check(command);
            if (error) return error;
        }
        int expected = 0;
        if (!atomic_compare_exchange_strong(&ashell_exec_in_flight, &expected, 1)) return EBUSY;
        int error = ENOMEM, peer = -1;
        pane_job *job = calloc(1, sizeof(*job));
        if (!job) { atomic_store(&ashell_exec_in_flight, 0); return ENOMEM; }
        job->peer_control = -1;
        job->completion_writer = -1;
        job->directory_fd = -1;
        job->executable_fd = -1;
        error = pthread_mutex_init(&job->mutex, NULL);
        if (error) { free(job); atomic_store(&ashell_exec_in_flight, 0); return error; }
        error = pthread_cond_init(&job->ready, NULL);
        if (error) {
            pthread_mutex_destroy(&job->mutex);
            free(job);
            atomic_store(&ashell_exec_in_flight, 0);
            return error;
        }
        job->refs = 1;
        job->admission = admission;
        job->logical_pid = logical_pid;
        job->cols = cols;
        job->rows = rows;
        snprintf(job->key, sizeof(job->key), "herdr-pane-%s", NSUUID.UUID.UUIDString.UTF8String);
        job->command = strdup(command);
        job->cwd = strdup(cwd);
        job->previous_cwd = getcwd(NULL, 0);
        job->env = calloc(env_count + 1, sizeof(char *));
        error = ENOMEM;
        if (!job->command || !job->cwd || !job->env) goto failed;
        if (!job->previous_cwd) { error = errno; goto failed; }
        for (size_t i = 0; i < env_count; i++) {
            job->env[i] = strdup(envp[i]);
            if (!job->env[i]) goto failed;
        }
        if (argv) {
            job->directory_fd = fcntl(cwd_fd, F_DUPFD_CLOEXEC, 0);
            if (job->directory_fd == -1) { error = errno; goto failed; }
            if (executable_fd >= 0) {
                job->executable_fd = fcntl(executable_fd, F_DUPFD_CLOEXEC, 0);
                if (job->executable_fd == -1) { error = errno; goto failed; }
            }
            job->registered_root = registered_root;
            job->argv = calloc(arg_count + 1, sizeof(char *));
            if (!job->argv) goto failed;
            for (size_t i = 0; i < arg_count; i++) {
                job->argv[i] = strdup(argv[i]);
                if (!job->argv[i]) goto failed;
            }
        }
        if (native) {
            if (descriptor_count != 3 || metadata_size || executable_fd != -1) { error = EINVAL; goto failed; }
            for (int i = 0; i < 3; i++) {
                if (descriptors[i].slot != i || descriptors[i].flags) { error = EINVAL; goto failed; }
                int fd = fcntl(descriptors[i].fd, F_DUPFD_CLOEXEC, 0);
                if (fd < 0) { error = errno; goto failed; }
                int flags = i ? 0 : fcntl(fd, F_GETFL);
                // Native replacement must preserve an intentionally write-only stdin.
                if (flags >= 0) job->native_streams[i] = fdopen(fd, i || (flags & O_ACCMODE) == O_WRONLY ? "w" : "r");
                if (!job->native_streams[i]) { error = errno; close(fd); goto failed; }
            }
        } else if (descriptor_count) {
            job->inherited = calloc(descriptor_count, sizeof(*job->inherited));
            if (!job->inherited) goto failed;
            error = herdr_copy_process_descriptors(descriptors, descriptor_count, job->inherited);
            if (error) goto failed;
            job->inherited_count = descriptor_count;
        }
        if (metadata_size) {
            job->directory_metadata = malloc(metadata_size);
            if (!job->directory_metadata) { error = ENOMEM; goto failed; }
            memcpy(job->directory_metadata, directory_metadata, metadata_size);
            job->directory_metadata_size = metadata_size;
            job->inherited_complete = herdr_process_table_is_exact(directory_metadata, metadata_size);
        }
        int fds[2];
        int wants_pty = 0;
        if (!argv) for (size_t i = 0; i < env_count; i++)
            if (!strcmp(envp[i], "HERDR_IOS_PTY=1")) wants_pty = 1;
        // Only a parked extension command, never a legacy app-thread pane,
        // can own a controlling terminal for its whole process.
        job->kernel_pty = wants_pty && admission == PANE_PARKED;
        if (wants_pty) {
            struct winsize size = {.ws_col = (unsigned short)cols, .ws_row = (unsigned short)rows};
            const char *operation = "openpty";
            error = openpty(&fds[0], &fds[1], NULL, NULL, &size) ? errno : 0;
            if (!error && job->kernel_pty) {
                operation = "TIOCSCTTY";
                if (ioctl(fds[1], TIOCSCTTY, 0)) {
                    error = errno;
                    close(fds[0]); close(fds[1]);
                }
            }
            if (error) {
                NSLog(@"Herdr pane: %s failed errno=%d (%s)", operation, error, strerror(error));
                if (error != EPERM || (TARGET_OS_SIMULATOR && job->kernel_pty)) goto failed;
                // A sandbox refusal remains a socket pane, not a controlling tty.
                wants_pty = job->kernel_pty = 0;
                for (size_t i = 0; i < env_count; i++)
                    if (!strcmp(job->env[i], "HERDR_IOS_PTY=1"))
                        memcpy(job->env[i], "HERDR_IOS_PTY=0", sizeof("HERDR_IOS_PTY=0"));
            } else job->is_pty = 1;
        }
        if (!wants_pty && socketpair(AF_UNIX, SOCK_STREAM, 0, fds)) { error = errno; goto failed; }
        job->logical_terminal = !argv && admission == PANE_PARKED && options->tty && !options->separate_stderr && !job->is_pty;
        peer = fds[0];
        int child = fds[1];
        if (admission == PANE_PARKED && !argv && setenv("HERDR_IOS_PTY", job->kernel_pty ? "1" : "0", 1)) {
            error = errno; close(child); goto failed;
        }
        if (job->is_pty) {
            struct termios settings;
            if (tcgetattr(child, &settings)) { error = errno; close(child); goto failed; }
            if (settings.c_cc[VEOF] == _POSIX_VDISABLE) { error = ENOTSUP; close(child); goto failed; }
            job->eof_key = settings.c_cc[VEOF];
            // Legacy app-thread panes share a kernel process. Only a worker
            // with its own controlling terminal can use kernel ISIG delivery.
            if (job->kernel_pty) settings.c_lflag |= ISIG;
            else settings.c_lflag &= ~ISIG;
            settings.c_iflag |= ICRNL;
            settings.c_oflag |= OPOST | ONLCR;
            error = tcsetattr(child, TCSANOW, &settings) ? errno : 0;
        } else {
            error = socket_options(peer);
            if (!error) error = socket_options(child);
        }
        if (error) { close(child); goto failed; }
        job->peer_control = dup(peer);
        if (job->peer_control < 0) { error = errno; close(child); goto failed; }
        error = job->is_pty ? (fcntl(job->peer_control, F_SETFD, FD_CLOEXEC) ? errno : 0) : socket_options(job->peer_control);
        if (!error && job->is_pty && fcntl(peer, F_SETFD, FD_CLOEXEC)) error = errno;
        if (error) { close(child); goto failed; }
        if (options->separate_stderr) {
            int pair[2];
            if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair)) { error = errno; close(child); goto failed; }
            peer_err = pair[0];
            err_child = pair[1];
            error = socket_options(peer_err);
            if (!error) error = socket_options(err_child);
            if (error) { close(child); goto failed; }
        }
        for (int i = 0; i < 3; i++) {
            int fd = i == 0 ? child : i == 2 && err_child >= 0 ? err_child : dup(child);
            if (i == 2 && fd == err_child) err_child = -1;
            if (fd < 0) { error = errno; goto failed; }
            job->streams[i] = fdopen(fd, i == 0 ? "r" : "w");
            if (!job->streams[i]) { error = errno; close(fd); goto failed; }
            if (fcntl(fd, F_SETFD, FD_CLOEXEC)) { error = errno; goto failed; }
            /* Match terminal stdout: libedit flushes each completed redraw. */
            int buffering = !job->is_pty && i == 1 ? _IOLBF : _IONBF;
            if (setvbuf(job->streams[i], NULL, buffering, 0)) { error = EIO; goto failed; }
        }
        if (!options->tty) {
            job->session_in = fopen("/dev/null", "r");
            job->session_out = fopen("/dev/null", "w");
            job->session_err = fopen("/dev/null", "w");
            if (!job->session_in || !job->session_out || !job->session_err) { error = errno; goto failed; }
        }
        if (!job->is_pty) error = prepare_input_relay(job);
        if (!error) error = ashell_register_owned_streams(job->streams[0], job->streams[1], job->streams[2], &job->registration);
        if (error) goto failed;
        if (job->kernel_pty) {
            int slave = fileno(job->streams[0]);
            // Check against the real PID, not ios_system's broker-scoped
            // getpid/getpgrp wrappers, before a lease is bound.
            pid_t pid = NSProcessInfo.processInfo.processIdentifier;
            pid_t foreground = tcgetpgrp(slave);
            if (foreground != pid) { error = foreground < 0 ? errno : EIO; goto failed; }
            NSLog(@"Herdr pane: controlling PTY sid=%d foreground=%d", pid, foreground);
        }
        pthread_attr_t attributes;
        error = pthread_attr_init(&attributes);
        if (error) goto failed;
        error = pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
        pthread_t thread;
        job->refs = 2;
        if (!error) error = pthread_create(&thread, &attributes, run_pane, job);
        pthread_attr_destroy(&attributes);
        if (error) { job->refs = 1; goto failed; }
        pthread_mutex_lock(&job->mutex);
        while (!job->initialized) pthread_cond_wait(&job->ready, &job->mutex);
        error = job->startup_error;
        pthread_mutex_unlock(&job->mutex);
        if (error) { close(peer); if (peer_err >= 0) close(peer_err); drop_reference(job); return error; }
        *fd_out = peer;
        options->stderr_fd = peer_err;
        *job_out = job;
        return 0;
failed:
        close_streams(job);
        if (err_child >= 0) close(err_child);
        if (peer >= 0) close(peer);
        if (peer_err >= 0) close(peer_err);
        drop_reference(job);
        atomic_store(&ashell_exec_in_flight, 0);
        return error;
    }
}

int herdr_pane_spawn_ex(const char *command, const char *cwd, unsigned cols, unsigned rows,
                        const char *const *envp, herdr_pane_options *options,
                        int *fd_out, void **job_out) {
    return create_pane(command, cwd, cols, rows, envp, options, PANE_IMMEDIATE, NULL, -1, 0, NULL, 0, NULL, 0, -1, false, fd_out, job_out);
}

int herdr_worker_pane_prepare(const char *command, const char *cwd, unsigned cols, unsigned rows,
                              const char *const *envp, herdr_pane_options *options,
                              int *fd_out, void **job_out) {
    return create_pane(command, cwd, cols, rows, envp, options, PANE_PARKED, NULL, -1, 0, NULL, 0, NULL, 0, -1, false, fd_out, job_out);
}

int herdr_worker_pane_prepare_registered(const char *image, pid_t logical_pid, const char *const *argv, const char *cwd,
                                        int directory_fd, const char *const *envp,
                                        const herdr_process_descriptor *descriptors, size_t count,
                                        int *output, int *error_output, void **job) {
    return herdr_worker_pane_prepare_registered_with_capabilities(image, logical_pid, argv, cwd, directory_fd, envp,
                                                                  descriptors, count, NULL, 0, -1, output, error_output, job);
}

int herdr_worker_pane_prepare_registered_with_capabilities(const char *image, pid_t logical_pid, const char *const *argv,
                                        const char *cwd, int directory_fd, const char *const *envp,
                                        const herdr_process_descriptor *descriptors, size_t count,
                                        const void *directory_metadata, size_t metadata_size, int executable_fd,
                                        int *output, int *error_output, void **job) {
    if (!argv || directory_fd < 0 || logical_pid <= 0 || !error_output) return EINVAL;
    herdr_pane_options options = { .size = sizeof(options), .separate_stderr = 1 };
    int error = create_pane(image, cwd, 80, 24, envp, &options, PANE_PARKED, argv, directory_fd, logical_pid, descriptors, count,
                            directory_metadata, metadata_size, executable_fd, false, output, job);
    *error_output = options.stderr_fd;
    return error;
}

int herdr_worker_pane_prepare_native(const char *image, pid_t logical_pid, const char *const *argv,
                                    const char *cwd, int directory_fd, const char *const *envp,
                                    const herdr_process_descriptor *streams, size_t count,
                                    int *output, int *error_output, void **job) {
    if (!argv || directory_fd < 0 || logical_pid <= 0 || !error_output) return EINVAL;
    herdr_pane_options options = { .size = sizeof(options), .separate_stderr = 1 };
    int error = create_pane(image, cwd, 80, 24, envp, &options, PANE_PARKED, argv, directory_fd, logical_pid, streams, count,
                            NULL, 0, -1, true, output, job);
    *error_output = options.stderr_fd;
    return error;
}

int herdr_worker_pane_commit(void *handle) {
    return herdr_worker_pane_commit_reporting(handle, -1);
}

int herdr_worker_pane_commit_reporting(void *handle, int writer) {
    if (!handle) { if (writer >= 0) close(writer); return EINVAL; }
    pane_job *job = handle;
    pthread_mutex_lock(&job->mutex);
    int error = 0;
    switch (job->admission) {
        case PANE_PARKED:
            job->completion_writer = writer;
            writer = -1;
            job->admission = PANE_COMMITTED;
            pthread_cond_broadcast(&job->ready);
            break;
        case PANE_COMMITTED: break;
        case PANE_ABORTED: error = ECANCELED; break;
        case PANE_IMMEDIATE: error = EINVAL; break;
    }
    pthread_mutex_unlock(&job->mutex);
    if (writer >= 0) close(writer);
    return error;
}

int herdr_pane_poll(void *handle, int *status_out) {
    return herdr_pane_poll_usage(handle, status_out, NULL, NULL);
}

int herdr_pane_poll_usage(void *handle, int *status_out, struct rusage *usage_out, int *usage_available) {
    if (usage_available) *usage_available = 0;
    if (!handle || !status_out) return -EINVAL;
    pane_job *job = handle;
    pthread_mutex_lock(&job->mutex);
    int result = job->completion_error ? -job->completion_error : job->done;
    if (job->done) {
        *status_out = job->status;
        if (usage_out && job->usage_available) *usage_out = job->usage;
        if (usage_available) *usage_available = job->usage_available;
    }
    pthread_mutex_unlock(&job->mutex);
    return result;
}

int herdr_pane_state(void *handle, char *command, size_t capacity, int *pid_out) {
    if (!handle || !command || !capacity || !pid_out) return EINVAL;
    pane_job *job = handle;
    pthread_mutex_lock(&job->mutex);
    int error = job->done ? ESRCH : ashell_owned_command_name(job->streams[1], command, capacity);
    *pid_out = getpid();
    pthread_mutex_unlock(&job->mutex);
    return error;
}

#ifndef ASHELL_HOST_PANE
int herdr_worker_pane_copy_logical_terminal(void *handle, int *input_out, int *output_out) {
    if (!handle || !input_out || !output_out) return EINVAL;
    *input_out = *output_out = -1;
    pane_job *job = handle;
    pthread_mutex_lock(&job->mutex);
    int error = job->admission == PANE_PARKED && !job->done ? 0 : ESRCH;
    if (!error && job->logical_terminal) {
        *input_out = fcntl(fileno(job->streams[0]), F_DUPFD_CLOEXEC, 0);
        if (*input_out < 0) error = errno;
        else {
            *output_out = fcntl(fileno(job->streams[1]), F_DUPFD_CLOEXEC, 0);
            if (*output_out < 0) {
                error = errno;
                close(*input_out);
                *input_out = -1;
            }
        }
    }
    pthread_mutex_unlock(&job->mutex);
    return error;
}
#endif

int herdr_pane_resize(void *handle, unsigned cols, unsigned rows) {
    if (!handle || !cols || cols > 9999 || !rows || rows > 9999) return EINVAL;
    pane_job *job = handle;
    pthread_mutex_lock(&job->mutex);
    int error = job->done ? ESRCH : 0;
    NSLog(@"Herdr pane lifecycle: resize key=%s cols=%u rows=%u error=%d", job->key, cols, rows, error);
    if (!error && job->is_pty) {
        struct winsize size = {.ws_col = (unsigned short)cols, .ws_row = (unsigned short)rows};
        if (ioctl(job->peer_control, TIOCSWINSZ, &size)) error = errno;
    }
    if (!error) {
        job->cols = cols;
        job->rows = rows;
        ios_setWindowSize((int)cols, (int)rows, job->key);
        if (job->input_relay) {
            struct kevent event;
            EV_SET(&event, 1, EVFILT_USER, 0, NOTE_TRIGGER, 0, NULL);
            if (kevent(job->input_relay->editor_events, &event, 1, NULL, 0, NULL)) error = errno;
        }
    }
    pthread_mutex_unlock(&job->mutex);
    return error;
}

int herdr_pane_close_stdin(void *handle) {
    if (!handle) return EINVAL;
    pane_job *job = handle;
    pthread_mutex_lock(&job->mutex);
    int error = 0;
    if (!job->done && !job->input_closed) {
        if (job->is_pty) {
            // PTYs have no half-close. Request EOF through the terminal's configured key;
            // canonical readers and libedit handle it, arbitrary raw readers may not.
            // libedit temporarily disables VEOF in raw mode; retain the initial key
            // that its line editor binds, rather than injecting _POSIX_VDISABLE.
            unsigned char eof[2] = {job->eof_key, job->eof_key};
            size_t sent = 0;
            while (sent < sizeof(eof)) {
                ssize_t n = write(job->peer_control, eof + sent, sizeof(eof) - sent);
                if (n < 0 && errno == EINTR) continue;
                if (n <= 0) { error = n < 0 ? errno : EIO; break; }
                sent += (size_t)n;
            }
        } else if (shutdown(job->peer_control, SHUT_WR)) error = errno;
        if (!error) job->input_closed = 1;
    }
    pthread_mutex_unlock(&job->mutex);
    return error;
}

#ifndef ASHELL_HOST_PANE
int herdr_worker_pane_signal_foreground(void *handle, int signal) {
    if (!handle) return ESRCH;
    pane_job *job = handle;
    pthread_mutex_lock(&job->mutex);
    int error = !job->logical_terminal ? ENOTSUP : job->done ? ESRCH : 0;
    pthread_t thread = NULL;
    if (!error) {
        int pid = atomic_load(&foreground_command_pid);
        if (pid > 0) thread = ios_getThreadId(pid);
    }
    if (!error && (!thread || thread == (pthread_t)-1)) error = ESRCH;
    if (!error) error = pthread_kill(thread, signal);
    pthread_mutex_unlock(&job->mutex);
    return error;
}
#endif

int herdr_pane_interrupt(void *handle) {
    if (!handle) return EINVAL;
    pane_job *job = handle;
    pthread_mutex_lock(&job->mutex);
    int error = job->done ? ESRCH : 0;
    pthread_t foreground = 0;
    struct termios settings;
    if (!error && job->is_pty) {
        if (tcgetattr(job->peer_control, &settings)) error = errno;
        else if (job->kernel_pty) {
            if (!(settings.c_lflag & ISIG) || settings.c_cc[VINTR] == _POSIX_VDISABLE) error = ENOTSUP;
            else {
                ssize_t sent;
                do { sent = write(job->peer_control, &settings.c_cc[VINTR], 1); } while (sent < 0 && errno == EINTR);
                if (sent != 1) error = sent < 0 ? errno : EIO;
            }
            pthread_mutex_unlock(&job->mutex);
            return error;
        }
        // Raw readers (libedit, Codex, Helix) own their Ctrl-C binding.
        else if (!(settings.c_lflag & ICANON)) error = ENOTSUP;
    }
    if (!error) {
        ios_switchSession(job->key);
        const char *name = ios_progname();
        if (!name || !strcmp(name, "dash") || !strcmp(name, "sh")) error = ENOTSUP;
        else {
            int pid = atomic_load(&foreground_command_pid);
            foreground = pid > 0 ? ios_getThreadId(pid) : NULL;
            if (!foreground || foreground == (pthread_t)-1) error = ESRCH;
        }
    }
    pthread_mutex_unlock(&job->mutex);
    if (error) return error;
    // Never cancel a shell waiter: cancellation of pthread_cond_wait can leave
    // the stock completion mutex locked. Raw TUIs already use the ETX path.
    return pthread_equal(foreground, pthread_self()) ? ESRCH : pthread_cancel(foreground);
}

int herdr_pane_cancel(void *handle) {
    if (!handle) return EINVAL;
    pane_job *job = handle;
    pthread_mutex_lock(&job->mutex);
    int error = 0;
    if (job->admission == PANE_PARKED) {
        job->admission = PANE_ABORTED;
        pthread_cond_broadcast(&job->ready);
    } else if (job->admission != PANE_ABORTED) error = job->done ? ESRCH : ENOTSUP;
    pthread_mutex_unlock(&job->mutex);
    return error;
}

void herdr_pane_release(void *handle) {
    if (!handle) return;
    if (herdr_pane_cancel(handle)) herdr_pane_close_stdin(handle);
    pane_job *job = handle;
    pthread_mutex_lock(&job->mutex);
    NSLog(@"Herdr pane lifecycle: release key=%s done=%d", job->key, job->done);
    // Do not keep a hidden reader alive after the consumer closes its own fd:
    // abandoned output must reach EPIPE, rather than filling an unread socket forever.
    if (job->peer_control >= 0) close(job->peer_control);
    job->peer_control = -1;
    pthread_mutex_unlock(&job->mutex);
    drop_reference(handle);
}

// Keep the public Dash callbacks paired with the retained private runner.
__attribute__((used, visibility("default"))) int ashell_pane_wait_editor_input(FILE *input) { return herdr_pane_wait_editor_input(input); }
__attribute__((used, visibility("default"))) int ashell_pane_begin_foreground_input(FILE **input, void **token) { return herdr_pane_begin_foreground_input(input, token); }
__attribute__((used, visibility("default"))) int ashell_pane_end_foreground_input(void *token) { return herdr_pane_end_foreground_input(token); }
#ifndef ASHELL_HOST_PANE
__attribute__((used, visibility("default"))) int ashell_pane_exchange_foreground_pid(int pid) { return herdr_pane_exchange_foreground_pid(pid); }
#endif
