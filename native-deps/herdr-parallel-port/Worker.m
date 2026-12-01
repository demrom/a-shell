#import "PaneWire.h"
#import "ios_system/ios_system.h"
#include "ios_spawn.h"

#include "herdr_pane.h"
#include <TargetConditionals.h>
#include <unistd.h>
#include <stdlib.h>
#include <stddef.h>
#include <stdatomic.h>
#include <dirent.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <locale.h>
#include <limits.h>
#include <signal.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <termios.h>
#undef kill
#include <poll.h>

// ios_system discovers these stock host callbacks with dlsym. Each extension
// owns one shell; its socket already carries input directly to the command.
static atomic_bool interactive_input;
__attribute__((used, visibility("default"))) void startInteractive(void) { atomic_store(&interactive_input, true); }
__attribute__((used, visibility("default"))) void stopInteractive(void) { atomic_store(&interactive_input, false); }
__attribute__((used, visibility("default"))) int storeInteractive(void) { return atomic_load(&interactive_input); }

// The stock host clear command calls its UIKit delegate. Workers clear through
// the terminal stream, just like an external terminal command.
__attribute__((used, visibility("default"))) int clear(int argc, char **argv) {
    if (!thread_stdout) return 1;
    return fputs("\033[H\033[2J", thread_stdout) == EOF || fflush(thread_stdout) == EOF ? 1 : 0;
}

static int check_directory(NSURL *url) {
    DIR *directory = opendir(url.fileSystemRepresentation);
    if (!directory) return errno;
    return closedir(directory) == 0 ? 0 : errno;
}

static int check_documents_write(NSURL *documents, NSString *probe) {
    NSString *parent = probe.stringByDeletingLastPathComponent.stringByResolvingSymlinksInPath;
    if (![parent isEqualToString:documents.path.stringByResolvingSymlinksInPath] ||
        ![probe.lastPathComponent hasPrefix:@".herdr-pane-access."]) return EINVAL;
    int directory = open(probe.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (directory < 0) return errno;
    int fd = openat(directory, "capability", O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) { int code = errno; close(directory); return code; }
    const char expected = 'H';
    char observed = 0;
    int code = 0;
    if (write(fd, &expected, 1) != 1) code = errno ? errno : EIO;
    else if (lseek(fd, 0, SEEK_SET) < 0) code = errno;
    else if (read(fd, &observed, 1) != 1) code = errno ? errno : EIO;
    else if (observed != expected) code = EIO;
    if (close(fd) && !code) code = errno;
    if (unlinkat(directory, "capability", 0) && !code) code = errno;
    if (close(directory) && !code) code = errno;
    return code;
}

@interface BrokerAttachment : NSObject
@property(nonatomic, strong) NSXPCListenerEndpoint *endpoint;
@property(nonatomic, strong) NSXPCConnection *connection;
- (id<HerdrSpawnBrokerWire>)proxy;
- (void)close;
@end
@implementation BrokerAttachment
- (void)discard:(NSXPCConnection *)connection {
    @synchronized (self) { if (self.connection == connection) self.connection = nil; }
    [connection invalidate];
}
- (id<HerdrSpawnBrokerWire>)proxy {
    NSXPCConnection *connection;
    @synchronized (self) {
        if (!self.endpoint) return nil;
        if (!self.connection) {
            NSXPCConnection *created = [[NSXPCConnection alloc] initWithListenerEndpoint:self.endpoint];
            self.connection = created;
            created.remoteObjectInterface = herdr_spawn_broker_wire_interface();
            __weak BrokerAttachment *owner = self;
            __weak NSXPCConnection *current = created;
            created.interruptionHandler = ^{ [owner discard:current]; };
            [created resume];
        }
        connection = self.connection;
    }
    return [connection synchronousRemoteObjectProxyWithErrorHandler:^(NSError *failure) {
        [self discard:connection];
    }];
}
- (void)close {
    NSXPCConnection *connection;
    @synchronized (self) {
        connection = self.connection;
        self.connection = nil;
        self.endpoint = nil;
    }
    [connection invalidate];
}
@end

// This translation unit reports and signals the kernel executor, never the
// logical process ID exported by ios_system to native programs.
#define getpid() ((pid_t)NSProcessInfo.processInfo.processIdentifier)

@class HerdrRegisteredChild;
static id<HerdrSpawnBrokerWire> spawnBroker;
static BrokerAttachment *boundBroker;
static NSMutableDictionary<NSNumber *, HerdrRegisteredChild *> *nativeChildren;
static _Atomic(pid_t) logicalWorkerPID;
static pthread_mutex_t nativeSignalLock = PTHREAD_MUTEX_INITIALIZER;
static BOOL nativeSignalSetup;
static ios_worker_spawn_setup nativeSignals;
static sigset_t pendingNativeSignals;
static pthread_t nativeCommandThread;
// Protected by nativeSignalLock; only an active WASI lease can subscribe.
static unsigned wasiSignalInterest, wasiSignalPending;

// The worker stays runnable; only a leased WASI command parks at a host-call
// boundary. The control channel never waits for that guest to park.
static pthread_mutex_t guestJobLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t guestJobResume = PTHREAD_COND_INITIALIZER;
static BOOL guestJobRequested, guestJobParked;

__attribute__((used, visibility("default"))) void herdr_worker_guest_checkpoint(void) {
    int cancellation;
    pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &cancellation);
    pthread_mutex_lock(&guestJobLock);
    while (guestJobRequested) {
        guestJobParked = YES;
        pthread_cond_wait(&guestJobResume, &guestJobLock);
    }
    guestJobParked = NO;
    pthread_mutex_unlock(&guestJobLock);
    pthread_setcancelstate(cancellation, NULL);
}

__attribute__((used, visibility("default"))) void herdr_worker_guest_wait_readable(int fd) {
    int flags = fcntl(fd, F_GETFL);
    struct stat info;
    if (flags < 0 || (flags & O_NONBLOCK) || fstat(fd, &info) ||
        !(S_ISFIFO(info.st_mode) || S_ISSOCK(info.st_mode))) return;
    struct pollfd input = {.fd = fd, .events = POLLIN};
    // An idle pipe reader still needs to reach STOP without consuming input.
    do { herdr_worker_guest_checkpoint(); } while (poll(&input, 1, 50) == 0);
    herdr_worker_guest_checkpoint();
}

static unsigned wasi_signal_bit(int signal) {
    if (signal == SIGINT) return 1;
    if (signal == SIGTERM) return 2;
    return 0;
}

static void signal_executor(int signal) {
    int (*send)(int) = dlsym(RTLD_DEFAULT, "ios_signal_executor");
    if (send) send(signal);
    else kill(getpid(), signal);
}

#define HERDR_REGISTERED_CHILD_IMPLEMENTATION
#import "RegisteredChild.h"

static int worker_prepare_registered_child(const char *image, const char *const *argv, int cwd, int executable, const char *const *envp,
    const herdr_process_descriptor *descriptors, size_t count, const void *metadata, size_t size,
    const herdr_wasi_spawn_setup *setup, void **out) {
    if (!out) return EINVAL;
    *out = NULL;
    @autoreleasepool {
        BrokerAttachment *attachment;
        id<HerdrSpawnBrokerWire> fallback;
        @synchronized (BrokerAttachment.class) { attachment = boundBroker; fallback = spawnBroker; }
        if (!attachment && !fallback) return ENOTSUP;
        int error;
        NSData *attributes = setup ? [NSData dataWithBytes:setup length:sizeof(*setup)] : nil;
        HerdrRegisteredChild *child = prepare_registered_child(^id<HerdrSpawnBrokerWire> {
            return attachment ? [attachment proxy] : fallback;
        }, image, argv, cwd, executable, envp, descriptors, count, metadata, size, nil, attributes, nil, nil, &error);
        if (child) *out = (__bridge_retained void *)child;
        return error;
    }
}

__attribute__((used, visibility("default")))
int herdr_worker_prepare_registered_child(const char *image, const char *const *argv, int cwd, int executable, const char *const *envp,
    const herdr_process_descriptor *descriptors, size_t count, const void *metadata, size_t size, void **out) {
    return worker_prepare_registered_child(image, argv, cwd, executable, envp, descriptors, count, metadata, size, NULL, out);
}

__attribute__((used, visibility("default")))
int herdr_worker_prepare_wasi_child(const char *image, const char *const *argv, int cwd, int executable, const char *const *envp,
    const herdr_process_descriptor *descriptors, size_t count, const void *metadata, size_t size,
    const herdr_wasi_spawn_setup *setup, void **out) {
    if (!setup) return EINVAL;
    return worker_prepare_registered_child(image, argv, cwd, executable, envp, descriptors, count, metadata, size, setup, out);
}

__attribute__((used, visibility("default"))) int herdr_worker_process_control(int operation, pid_t target, int value) {
    @autoreleasepool {
        BrokerAttachment *attachment;
        @synchronized (BrokerAttachment.class) { attachment = boundBroker; }
        if (!attachment) return -ENOTSUP;
        if (operation == HERDR_PROCESS_SIGNAL_POLL) {
            herdr_worker_guest_checkpoint();
            if (target != 0 || value < 0 || value > 3) return -EINVAL;
            pthread_mutex_lock(&nativeSignalLock);
            unsigned pending = wasiSignalPending;
            wasiSignalPending = 0;
            wasiSignalInterest = (unsigned)value;
            pthread_mutex_unlock(&nativeSignalLock);
            return (int)pending;
        }
        __block int result = -EPIPE;
        [[attachment proxy] processControlV1:operation target:target value:value reply:^(int status) { result = status; }];
        return result;
    }
}

__attribute__((used, visibility("default")))
int herdr_worker_command_terminal(int fd, bool attach) {
    @autoreleasepool {
        id<HerdrSpawnBrokerWire> broker;
        @synchronized (BrokerAttachment.class) { broker = spawnBroker; }
        if (!broker) return EPIPE;
        NSFileHandle *file = [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:NO];
        __block int result = EPIPE;
        [broker commandTerminalV1:file attach:attach reply:^(int status) { result = status; }];
        return result;
    }
}

__attribute__((used, visibility("default")))
int herdr_worker_stream_terminal(int fd, int operation, int value, void *attrs) {
    @autoreleasepool {
        BrokerAttachment *attachment;
        id<HerdrSpawnBrokerWire> fallback;
        @synchronized (BrokerAttachment.class) { attachment = boundBroker; fallback = spawnBroker; }
        id<HerdrSpawnBrokerWire> broker = attachment ? [attachment proxy] : fallback;
        if (!broker) return -ENOTTY;
        if (fd < 0) return -EBADF;
        if (operation < HERDR_TTY_GETPGRP && !attrs) return -EFAULT;
        NSFileHandle *file = [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:NO];
        NSData *input = operation == HERDR_TTY_SETATTR
            ? [NSData dataWithBytes:attrs length:sizeof(herdr_terminal_state)] : [NSData data];
        __block int result = -EPIPE;
        [broker streamTerminalV1:file operation:operation value:value input:input reply:^(int status, NSData *output) {
            result = status;
            if (!status && operation == HERDR_TTY_GETATTR) {
                if (output.length != sizeof(herdr_terminal_state)) { result = -EPROTO; return; }
                [output getBytes:attrs length:sizeof(herdr_terminal_state)];
            }
        }];
        return !attachment && result == -ESRCH ? -ENOTTY : result;
    }
}

__attribute__((used, visibility("default")))
int herdr_worker_is_logical_terminal(int fd) {
    herdr_terminal_state state;
    return herdr_worker_stream_terminal(fd, HERDR_TTY_GETATTR, 0, &state) == 0;
}

// ios_system POSIX shims share the broker's terminal state with both WASI engines.
__attribute__((used, visibility("default")))
int ashell_worker_native_terminal_control(int fd, int operation, int value, struct termios *attrs) {
    if (operation != HERDR_TTY_GETATTR && operation != HERDR_TTY_SETATTR)
        return herdr_worker_stream_terminal(fd, operation, value, NULL);
    if (!attrs) return -EFAULT;
    _Static_assert(NCCS == sizeof(((herdr_terminal_state *)0)->cc), "terminal control characters");
    herdr_terminal_state state = {0};
    if (operation == HERDR_TTY_SETATTR) {
        state = (herdr_terminal_state){.iflag = attrs->c_iflag, .oflag = attrs->c_oflag,
            .cflag = attrs->c_cflag, .lflag = attrs->c_lflag,
            .ispeed = attrs->c_ispeed, .ospeed = attrs->c_ospeed};
        memcpy(state.cc, attrs->c_cc, sizeof(state.cc));
    }
    int result = herdr_worker_stream_terminal(fd, operation, value, &state);
    if (!result && operation == HERDR_TTY_GETATTR) {
        *attrs = (struct termios){.c_iflag = state.iflag, .c_oflag = state.oflag,
            .c_cflag = state.cflag, .c_lflag = state.lflag,
            .c_ispeed = state.ispeed, .c_ospeed = state.ospeed};
        memcpy(attrs->c_cc, state.cc, sizeof(state.cc));
    }
    return result;
}

__attribute__((used, visibility("default")))
int herdr_worker_open_null_device(int access, int *opened) {
    if (!opened) return EINVAL;
    *opened = -1;
    @autoreleasepool {
        BrokerAttachment *attachment;
        @synchronized (BrokerAttachment.class) { attachment = boundBroker; }
        if (!attachment) return ENOTSUP;
        __block int error = EPIPE;
        __block int fd = -1;
        [[attachment proxy] openNullDeviceV1:access reply:^(int status, NSFileHandle *file) {
            error = status;
            if (status) return;
            if (!file) { error = EPROTO; return; }
            fd = fcntl(file.fileDescriptor, F_DUPFD_CLOEXEC, 0);
            if (fd < 0) error = errno;
        }];
        *opened = fd;
        return error;
    }
}

__attribute__((used, visibility("default")))
int herdr_worker_open_readonly_file(int directory, const char *path, bool follow, int *opened) {
    if (!opened) return EINVAL;
    *opened = -1;
    if (!path || directory < 0) return EINVAL;
    @autoreleasepool {
        BrokerAttachment *attachment;
        @synchronized (BrokerAttachment.class) { attachment = boundBroker; }
        if (!attachment) return ENOTSUP;
        NSString *name = [NSString stringWithUTF8String:path];
        if (!name) return EILSEQ;
        NSFileHandle *root = [[NSFileHandle alloc] initWithFileDescriptor:directory closeOnDealloc:NO];
        __block int error = EPIPE;
        __block int result = -1;
        [[attachment proxy] openReadOnlyFileV1:root path:name follow:follow reply:^(int status, NSFileHandle *file) {
            error = status;
            if (status) return;
            if (!file) { error = EPROTO; return; }
            result = fcntl(file.fileDescriptor, F_DUPFD_CLOEXEC, 0);
            if (result < 0) error = errno;
        }];
        *opened = result;
        return error;
    }
}

static id<HerdrSpawnBrokerWire> native_broker(BrokerAttachment **attachment, id<HerdrSpawnBrokerWire> *fallback) {
    @synchronized (BrokerAttachment.class) { *attachment = boundBroker; *fallback = spawnBroker; }
    return *attachment ? [*attachment proxy] : *fallback;
}

__attribute__((used, visibility("default")))
int ashell_worker_native_process_control(int operation, pid_t target, int value) {
    @autoreleasepool {
        pid_t cached = atomic_load(&logicalWorkerPID);
        if (operation == HERDR_PROCESS_GETPID && cached > 0) return cached;
        BrokerAttachment *attachment;
        id<HerdrSpawnBrokerWire> fallback;
        id<HerdrSpawnBrokerWire> broker = native_broker(&attachment, &fallback);
        if (!broker) return -EPIPE; // Never escape to a kernel PID after losing the lease.
        __block int result = -EPIPE;
        [broker processControlV1:operation target:target value:value reply:^(int status) { result = status; }];
        if (operation == HERDR_PROCESS_GETPID && result > 0) atomic_store(&logicalWorkerPID, result);
        return result;
    }
}

__attribute__((used, visibility("default")))
int ashell_worker_posix_spawn(pid_t *pid, const char *image, const char *const *argv, const char *const *envp,
                             int cwd, const int *fds, const ios_worker_spawn_setup *setup) {
    if (!pid || !setup || !fds) return EINVAL;
    @autoreleasepool {
        BrokerAttachment *attachment;
        id<HerdrSpawnBrokerWire> fallback;
        if (!native_broker(&attachment, &fallback)) return attachment ? EPIPE : ENOTSUP;
        herdr_process_descriptor streams[] = {{.fd = fds[0], .slot = 0}, {.fd = fds[1], .slot = 1}, {.fd = fds[2], .slot = 2}};
        NSData *attributes = [NSData dataWithBytes:setup length:sizeof(*setup)];
        int error;
        HerdrRegisteredChild *child = prepare_registered_child(^id<HerdrSpawnBrokerWire> {
            return attachment ? [attachment proxy] : fallback;
        }, image, argv, cwd, -1, envp, streams, 3, NULL, 0, nil, nil, attributes, nil, &error);
        if (!child) return error;
        pid_t logical;
        do { error = [child commit:&logical]; } while (error == EINPROGRESS);
        if (!error) @synchronized (BrokerAttachment.class) {
            if (!nativeChildren) nativeChildren = [NSMutableDictionary new];
            nativeChildren[@(logical)] = child;
            *pid = logical;
        }
        return error;
    }
}

// Poll only this producer's committed native children. The broker serializes
// the actual reap and checks ownership; a logical group is not a wait grant.
__attribute__((used, visibility("default")))
pid_t ashell_worker_poll_spawn(pid_t selector, int *status, int peek, struct rusage *usage, int *available) {
    @autoreleasepool {
        NSDictionary<NSNumber *, HerdrRegisteredChild *> *snapshot;
        @synchronized (BrokerAttachment.class) { snapshot = [nativeChildren copy]; }
        if (!snapshot && selector < 128) return -ENOTSUP;
        if (selector == INT_MIN) return -EINVAL;
        int group = 0;
        if (selector <= 0 && selector != -1) {
            group = selector ? -selector : ashell_worker_native_process_control(HERDR_PROCESS_GETPGID, 0, 0);
            if (group < 0) return group;
        }
        BOOL running = NO;
        for (NSNumber *key in snapshot) {
            pid_t pid = key.intValue;
            if (selector > 0 && selector != pid) continue;
            if (group && ashell_worker_native_process_control(HERDR_PROCESS_GETPGID, pid, 0) != group) continue;
            HerdrRegisteredChild *child = snapshot[key];
            int packed;
            int result = peek ? [child peek] : [child reap:&packed usage:usage available:available];
            if ((!peek && result > 0) || result == -ECHILD || result == -ESRCH) @synchronized (BrokerAttachment.class) {
                if (nativeChildren[key] == child) [nativeChildren removeObjectForKey:key];
            }
            if (result == 0) running = YES;
            else if (result > 0) { if (!peek && status) *status = packed; return pid; }
            else if (result != -ECHILD && result != -ESRCH) return result;
        }
        return running ? 0 : -ECHILD;
    }
}

__attribute__((used, visibility("default")))
int ashell_worker_enter_native_spawn(void) {
    pthread_mutex_lock(&nativeSignalLock);
    int error = 0;
    sigset_t pending = 0;
    if (nativeSignalSetup) {
        struct sigaction action = {0};
        sigemptyset(&action.sa_mask);
        for (int number = 1; number < NSIG; number++) {
            if (number == SIGKILL || number == SIGSTOP) continue;
            if (sigismember(&nativeSignals.default_signals, number) == 1) action.sa_handler = SIG_DFL;
            else if (sigismember(&nativeSignals.ignored_signals, number) == 1) action.sa_handler = SIG_IGN;
            else continue;
            if (sigaction(number, &action, NULL)) { error = errno; break; }
        }
        if (!error) error = pthread_sigmask(SIG_SETMASK, &nativeSignals.signal_mask, NULL);
        if (!error) {
            nativeCommandThread = pthread_self();
            pending = pendingNativeSignals;
            sigemptyset(&pendingNativeSignals);
        }
    }
    pthread_mutex_unlock(&nativeSignalLock);
    for (int number = 1; number < NSIG; number++)
        if (sigismember(&pending, number) == 1) pthread_kill(pthread_self(), number);
    return error;
}

__attribute__((used, visibility("default")))
void ashell_worker_leave_native_spawn(void *unused) {
    (void)unused;
    pthread_mutex_lock(&nativeSignalLock);
    if (nativeCommandThread == pthread_self()) nativeCommandThread = NULL;
    pthread_mutex_unlock(&nativeSignalLock);
}

__attribute__((used, visibility("default"))) int herdr_worker_commit_registered_child(void *handle, pid_t *pid) {
    @autoreleasepool { return handle ? [(__bridge HerdrRegisteredChild *)handle commit:pid] : EINVAL; }
}
__attribute__((used, visibility("default"))) int herdr_worker_reap_registered_child(void *handle, int *status) {
    @autoreleasepool { return handle ? [(__bridge HerdrRegisteredChild *)handle reap:status] : -EINVAL; }
}
__attribute__((used, visibility("default"))) int herdr_worker_peek_registered_child(void *handle) {
    @autoreleasepool { return handle ? [(__bridge HerdrRegisteredChild *)handle peek] : -EINVAL; }
}
__attribute__((used, visibility("default"))) void herdr_worker_release_registered_child(void *handle) {
    @autoreleasepool { (void)(__bridge_transfer HerdrRegisteredChild *)handle; }
}

static void release_pane_wasi(void *job) { herdr_worker_release_registered_child(job); }

static int open_null_namespace(void) {
    char *path = strdup([NSTemporaryDirectory() stringByAppendingPathComponent:@"herdr-null.XXXXXX"].fileSystemRepresentation);
    if (!path) { errno = ENOMEM; return -1; }
    int fd = -1;
    if (mkdtemp(path)) {
        fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        int error = fd < 0 ? errno : 0;
        // Detach the empty directory before giving it to the guest. WasmKit
        // maps only /dev/null through the lease-bound broker callback.
        if (rmdir(path) && !error) { error = errno; close(fd); fd = -1; }
        errno = error;
    }
    int error = errno;
    free(path);
    errno = error;
    return fd;
}

static int run_pane_wasi(const char *engine, int argc, char **argv) {
    if (argc < 2 || !argv[1]) {
        fputs("Usage: wasm[kit] file.wasm [arguments...]\n", thread_stderr);
        return 2;
    }
    @autoreleasepool {
        if (!thread_stdin || !thread_stdout || !thread_stderr) return 126;
        int cwd = open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        int error = cwd < 0 ? errno : 0;
        int image = error ? -1 : openat(cwd, argv[1], O_RDONLY | O_CLOEXEC);
        if (!error && image < 0) error = errno;
        int dev = error ? -1 : open("/dev", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        BOOL nullOnly = !error && dev < 0 && (errno == EPERM || errno == EACCES);
        if (nullOnly) dev = open_null_namespace();
        if (!error && dev < 0) error = errno;
        void *job = NULL;
        if (!error) {
            // Reuse the pane's streams and give the new worker directory
            // capabilities, not the legacy interpreter's unrestricted preopen.
            const herdr_process_descriptor slots[] = {
                {fileno(thread_stdin), 0, HERDR_PROCESS_READ},
                {fileno(thread_stdout), 1, HERDR_PROCESS_WRITE},
                {fileno(thread_stderr), 2, HERDR_PROCESS_WRITE},
                {cwd, 3, 0}, {dev, 4, 0},
            };
            struct __attribute__((packed)) PaneDirectories {
                herdr_process_directory_slot exact, cwd;
                char dot[2];
                herdr_process_directory_slot devices;
                char dev[5];
            } metadata = {{-1, HERDR_PROCESS_EXACT_FDS}, {3, sizeof(".")}, ".", {4, sizeof("/dev")}, "/dev"};
            size_t slotCount = sizeof(slots) / sizeof(slots[0]);
            size_t metadataSize = sizeof(metadata);
            if (nullOnly) {
                metadata.devices.name_size = sizeof("/");
                metadata.dev[1] = '\0';
                metadataSize = offsetof(struct PaneDirectories, dev) + sizeof("/");
            }
            NSArray<NSString *> *environment = environmentAsArray();
            const char **env = calloc(environment.count + 1, sizeof(*env));
            if (!env) error = ENOMEM;
            else {
                for (NSUInteger i = 0; i < environment.count; ++i) env[i] = environment[i].UTF8String;
                error = herdr_worker_prepare_registered_child(engine, (const char *const *)(argv + 1),
                    cwd, image, env, slots, slotCount, &metadata, metadataSize, &job);
                free(env);
            }
        }
        if (dev >= 0) close(dev);
        if (image >= 0) close(image);
        if (cwd >= 0) close(cwd);
        if (!error && !job) error = EIO;
        if (!error) {
            int status = 0, received = 0;
            pid_t pid = 0;
            pthread_cleanup_push(release_pane_wasi, job);
            do {
                error = herdr_worker_commit_registered_child(job, &pid);
                if (error == EINPROGRESS) usleep(20000);
            } while (error == EINPROGRESS);
            if (!error) {
                do {
                    received = herdr_worker_reap_registered_child(job, &status);
                    if (!received) usleep(10000);
                } while (!received);
                if (received < 0) error = -received;
            }
            pthread_cleanup_pop(1);
            if (!error) return WIFEXITED(status) ? WEXITSTATUS(status) : WIFSIGNALED(status) ? 128 + WTERMSIG(status) : 125;
        }
        fprintf(thread_stderr, "%s: %s\n", argv[0], strerror(error));
        return 126;
    }
}

__attribute__((used, visibility("default"))) int herdr_pane_wasm(int argc, char **argv) {
    return run_pane_wasi("wasm-jsc", argc, argv);
}
__attribute__((used, visibility("default"))) int herdr_pane_wasmkit(int argc, char **argv) {
    return run_pane_wasi("wasmkit", argc, argv);
}

@interface BrokerRemoteChild : NSObject
@property(nonatomic, strong) id<HerdrSpawnBrokerWire> fallback;
@property(nonatomic, strong) BrokerAttachment *attachment;
@property(nonatomic, readonly) id<HerdrSpawnBrokerWire> broker;
@property(nonatomic, copy) NSString *token;
@property(nonatomic, strong) NSFileHandle *output;
@property(nonatomic, strong) NSFileHandle *errors;
@end
@implementation BrokerRemoteChild
- (id<HerdrSpawnBrokerWire>)broker { return self.attachment ? [self.attachment proxy] : self.fallback; }
- (void)dealloc { if (_token) [self.broker releaseChild:_token]; }
@end

static int broker_spawn(BOOL host, const char *command, const char *cwd, unsigned cols, unsigned rows, const char *const *envp, herdr_pane_options *options, int *fd_out, void **job_out) {
    if (fd_out) *fd_out = -1;
    if (job_out) *job_out = NULL;
    if (!options || options->size < sizeof(*options)) return EINVAL;
    options->stderr_fd = -1;
    if (!command || !*command || !cwd || cwd[0] != '/' || !cols || cols > 9999 || !rows || rows > 9999 || !fd_out || !job_out) return EINVAL;
    BrokerRemoteChild *child = [BrokerRemoteChild new];
    @synchronized (BrokerAttachment.class) {
        child.fallback = spawnBroker;
        child.attachment = boundBroker;
    }
    if (!child.fallback && !child.attachment) return ENOTSUP;
    NSMutableArray *env = [NSMutableArray new];
    for (size_t i = 0; envp && envp[i]; i++) [env addObject:@(envp[i])];
    __block int error = EPIPE;
    void (^reply)(int, NSString *, NSFileHandle *, NSFileHandle *) = ^(int code, NSString *token, NSFileHandle *output, NSFileHandle *errors) {
        error = code;
        if (error) return;
        child.token = token;
        child.output = output;
        child.errors = errors;
        if (!token) { error = EPROTO; return; }
        error = herdr_copy_pane_channels(output, errors, options->separate_stderr, fd_out, &options->stderr_fd);
    };
    if (host) [child.broker spawnHostChild:@(command) cwd:@(cwd) env:env cols:cols rows:rows tty:options->tty != 0 separateStderr:options->separate_stderr != 0 reply:reply];
    else [child.broker spawnChild:@(command) cwd:@(cwd) env:env cols:cols rows:rows tty:options->tty != 0 separateStderr:options->separate_stderr != 0 reply:reply];
    if (error) return error;
    *job_out = (__bridge_retained void *)child;
    return 0;
}
__attribute__((used, visibility("default"))) int ashell_worker_spawn_ex(const char *command, const char *cwd, unsigned cols, unsigned rows, const char *const *envp, herdr_pane_options *options, int *fd_out, void **job_out) {
    return broker_spawn(NO, command, cwd, cols, rows, envp, options, fd_out, job_out);
}
__attribute__((used, visibility("default"))) int ashell_worker_host_spawn_ex(const char *command, const char *cwd, unsigned cols, unsigned rows, const char *const *envp, herdr_pane_options *options, int *fd_out, void **job_out) {
    return broker_spawn(YES, command, cwd, cols, rows, envp, options, fd_out, job_out);
}
__attribute__((used, visibility("default"))) int ashell_worker_poll_usage(void *handle, int *status, struct rusage *usage_out, int *usage_available) {
    if (usage_available) *usage_available = 0;
    if (!handle || !status) return -EINVAL;
    BrokerRemoteChild *child = (__bridge BrokerRemoteChild *)handle;
    struct pollfd fd = { child.output.fileDescriptor, POLLIN, 0 };
    if (poll(&fd, 1, 0) < 0) return errno == EINTR ? 0 : -errno;
    if (fd.revents & POLLNVAL) return -EBADF;
    if (!(fd.revents & (POLLHUP | POLLERR))) return 0;
    __block int result = -EPIPE;
    [child.broker pollChildUsage:child.token reply:^(int value, int code, NSData *usage) {
        result = value;
        if (value == 1) *status = code;
        if (value == 1 && usage.length == sizeof(struct rusage)) {
            if (usage_out) memcpy(usage_out, usage.bytes, sizeof(struct rusage));
            if (usage_available) *usage_available = 1;
        }
    }];
    return result;
}
__attribute__((used, visibility("default"))) int ashell_worker_poll(void *handle, int *status) {
    return ashell_worker_poll_usage(handle, status, NULL, NULL);
}
__attribute__((used, visibility("default"))) int ashell_worker_close_stdin(void *handle) {
    if (!handle) return EINVAL;
    BrokerRemoteChild *child = (__bridge BrokerRemoteChild *)handle;
    __block int result = EPIPE;
    [child.broker closeChildInput:child.token reply:^(int code) { result = code; }];
    return result;
}
__attribute__((used, visibility("default"))) int ashell_worker_cancel(void *handle) {
    if (!handle) return EINVAL;
    BrokerRemoteChild *child = (__bridge BrokerRemoteChild *)handle;
    __block int result = EPIPE;
    [child.broker cancelChild:child.token reply:^(int code) { result = code; }];
    return result;
}
__attribute__((used, visibility("default"))) void ashell_worker_release(void *handle) {
    BrokerRemoteChild *child = (__bridge_transfer BrokerRemoteChild *)handle;
    (void)child;
}

// Host children use the same broker tokens and stream ownership as extension children.
__attribute__((used, visibility("default"))) int ashell_worker_host_poll(void *job, int *status) { return ashell_worker_poll(job, status); }
__attribute__((used, visibility("default"))) int ashell_worker_host_poll_usage(void *job, int *status, struct rusage *usage, int *available) { return ashell_worker_poll_usage(job, status, usage, available); }
__attribute__((used, visibility("default"))) int ashell_worker_host_close_stdin(void *job) { return ashell_worker_close_stdin(job); }
__attribute__((used, visibility("default"))) int ashell_worker_host_cancel(void *job) { return ashell_worker_cancel(job); }
__attribute__((used, visibility("default"))) void ashell_worker_host_release(void *job) { ashell_worker_release(job); }
__attribute__((used, visibility("default"))) int ashell_worker_host_resize(void *job, unsigned cols, unsigned rows) {
    if (!job) return EINVAL;
    BrokerRemoteChild *child = (__bridge BrokerRemoteChild *)job;
    __block int result = EPIPE;
    [child.broker resizeChild:child.token cols:cols rows:rows reply:^(int code) { result = code; }];
    return result;
}
__attribute__((used, visibility("default"))) int ashell_worker_host_interrupt(void *job) {
    if (!job) return EINVAL;
    BrokerRemoteChild *child = (__bridge BrokerRemoteChild *)job;
    __block int result = EPIPE;
    [child.broker interruptChild:child.token reply:^(int code) { result = code; }];
    return result;
}

@interface PaneService : NSObject <HerdrPaneWire>
@end

@implementation PaneService {
    void *_pane;
    NSUUID *_request;
    BOOL _guestJobControl;
    NSMutableArray<NSURL *> *_directories;
    BrokerAttachment *_attachment;
}
- (void)installBrokerConnection {
    NSXPCConnection *connection = NSXPCConnection.currentConnection;
    connection.remoteObjectInterface = herdr_spawn_broker_wire_interface();
    @synchronized (BrokerAttachment.class) {
        atomic_store(&logicalWorkerPID, 0);
        spawnBroker = [connection synchronousRemoteObjectProxyWithErrorHandler:^(NSError *failure) {
            NSLog(@"Herdr worker spawn broker disconnected: %@", failure);
        }];
    }
}
- (int)registerHeldWasm:(NSString *)name executable:(int)fd continuation:(BOOL)continuation {
    // Only this fixed embedded framework can register an engine entry. The
    // separately held executable is input bytes; it never reaches dlopen.
    static dispatch_once_t once;
    static bool wasmKit, wasmAOT;
    static int (*validateJSC)(int);
    dispatch_once(&once, ^{
        void *framework = dlopen("@rpath/WasmKitCommand.framework/WasmKitCommand", RTLD_NOW | RTLD_GLOBAL);
        if (!framework) {
            NSLog(@"Herdr held WASI launcher unavailable: %s", dlerror() ?: "missing framework");
            return;
        }
        if ((wasmKit = dlsym(framework, "wasmkit") != NULL)) replaceCommand(@"wasmkit", @"wasmkit", false);
        if (dlsym(framework, "ashell_wasm_jsc")) validateJSC = dlsym(framework, "ashell_wasm_jsc_validate");
        if (validateJSC) replaceCommand(@"wasm-jsc", @"ashell_wasm_jsc", false);
        wasmAOT = dlsym(framework, "ashell_wasm_aot") && dlsym(framework, "ashell_wasm_aot_prepare_indexed_fork");
        if (wasmAOT) replaceCommand(@"wasm-aot", @"ashell_wasm_aot", false);
    });
    if ([name isEqualToString:@"wasm-jsc"]) return validateJSC ? (continuation ? 0 : validateJSC(fd)) : ENOTSUP;
    if ([name isEqualToString:@"wasm-aot"]) return wasmAOT && continuation ? 0 : ENOTSUP;
    return wasmKit ? 0 : ENOTSUP;
}
- (void)prepareRegisteredPaneV2:(NSUUID *)request image:(NSString *)image pid:(pid_t)logicalPID argv:(NSArray<NSString *> *)argv cwd:(NSData *)cwd directory:(NSFileHandle *)handle env:(NSArray<NSString *> *)env handles:(NSArray<NSFileHandle *> *)handles slots:(NSData *)slots executable:(NSFileHandle *)executable continuation:(NSFileHandle * _Nullable)continuation reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply {
    [self prepareRegisteredPane:request image:image pid:logicalPID argv:argv cwd:cwd directory:handle env:env handles:handles slots:slots executable:executable continuation:continuation setup:nil reply:reply];
}
- (void)prepareNativePaneV1:(NSUUID *)request image:(NSString *)image pid:(pid_t)logicalPID argv:(NSArray<NSString *> *)argv cwd:(NSData *)cwd directory:(NSFileHandle *)handle env:(NSArray<NSString *> *)env handles:(NSArray<NSFileHandle *> *)handles slots:(NSData *)slots setup:(NSData *)setup reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply {
    if (setup.length != sizeof(ios_worker_spawn_setup)) { reply(EINVAL, nil, nil, getpid()); return; }
    [self prepareRegisteredPane:request image:image pid:logicalPID argv:argv cwd:cwd directory:handle env:env handles:handles slots:slots executable:nil continuation:nil setup:setup reply:reply];
}
- (void)prepareRegisteredPane:(NSUUID *)request image:(NSString *)image pid:(pid_t)logicalPID argv:(NSArray<NSString *> *)argv cwd:(NSData *)cwd directory:(NSFileHandle *)handle env:(NSArray<NSString *> *)env handles:(NSArray<NSFileHandle *> *)handles slots:(NSData *)slots executable:(NSFileHandle *)executable continuation:(NSFileHandle *)continuation setup:(NSData *)setup reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply {
    if (_pane) { reply(EBUSY, nil, nil, getpid()); return; }
    int error = request && cwd && image.length && logicalPID > 0 ? herdr_check_process_vector(@[image], NO) : EINVAL;
    if (!error) error = herdr_check_process_vector(argv, NO);
    if (!error) error = herdr_check_process_vector(env, YES);
    struct stat inherited;
    if (!error) error = herdr_directory_identity(handle, &inherited);
    if (!error && executable) error = herdr_check_process_executable(executable.fileDescriptor);
    if (!error && continuation) {
        if (!executable || (![image isEqualToString:@"wasmkit"] && ![image isEqualToString:@"wasm-jsc"] && ![image isEqualToString:@"wasm-aot"])) error = EINVAL;
        else error = herdr_check_process_executable(continuation.fileDescriptor);
    }
    herdr_process_descriptor descriptors[HERDR_PROCESS_DESCRIPTOR_LIMIT];
    if (!error) error = herdr_decode_process_descriptors(handles, slots, descriptors);
    if (error) { reply(error, nil, nil, getpid()); return; }
    BOOL stale = NO;
    NSError *failure = nil;
    NSURL *directory = [NSURL URLByResolvingBookmarkData:cwd
        options:NSURLBookmarkResolutionWithoutUI | NSURLBookmarkResolutionWithoutImplicitStartAccessing
        relativeToURL:nil bookmarkDataIsStale:&stale error:&failure];
    if (!directory || stale) {
        reply(stale ? ESTALE : [failure.domain isEqualToString:NSPOSIXErrorDomain] ? (int)failure.code : EIO, nil, nil, getpid());
        return;
    }
    BOOL scoped = [directory startAccessingSecurityScopedResource];
    struct stat granted;
    if (stat(directory.fileSystemRepresentation, &granted)) error = errno;
    else if (granted.st_dev != inherited.st_dev || granted.st_ino != inherited.st_ino) error = ESTALE;
    if (error) {
        if (scoped) [directory stopAccessingSecurityScopedResource];
        reply(error, nil, nil, getpid());
        return;
    }
    const char **args = calloc(argv.count + 1, sizeof(*args));
    const char **values = calloc(env.count + 1, sizeof(*values));
    int fd = -1, errfd = -1;
    if (!args || !values) error = ENOMEM;
    else {
        [self installBrokerConnection];
        for (NSUInteger i = 0; i < argv.count; i++) args[i] = argv[i].UTF8String;
        for (NSUInteger i = 0; i < env.count; i++) values[i] = env[i].UTF8String;
        initializeEnvironment();
        NSUInteger baseSize = handles.count * sizeof(herdr_process_slot);
        NSUInteger metadataSize = slots.length - baseSize;
        const void *metadata = metadataSize ? (const uint8_t *)slots.bytes + baseSize : NULL;
        BOOL jsc = [image isEqualToString:@"wasm-jsc"];
        BOOL aot = [image isEqualToString:@"wasm-aot"];
        if ((jsc || aot || continuation) && (!executable || !herdr_process_table_is_exact(metadata, metadataSize))) error = EINVAL;
        if (!error && executable && (jsc || aot || [image isEqualToString:@"wasmkit"])) {
            error = [self registerHeldWasm:image executable:executable.fileDescriptor continuation:continuation != nil];
        }
        void *fork = NULL;
        void (*releaseFork)(void *) = NULL;
        if (!error && continuation) {
            const char *preflight = aot ? "ashell_wasm_aot_prepare_indexed_fork" :
                jsc ? "ashell_wasm_jsc_prepare_indexed_fork" : "ashell_wasmkit_prepare_indexed_fork";
            int (*prepareFork)(int, int, void **) = dlsym(RTLD_DEFAULT, preflight);
            releaseFork = dlsym(RTLD_DEFAULT, "ashell_wasmkit_release_indexed_fork");
            error = prepareFork && releaseFork ? prepareFork(executable.fileDescriptor, continuation.fileDescriptor, &fork) : ENOTSUP;
            if (!error && !fork) error = EPROTO;
        }
        if (!error && setup) {
            if (metadataSize) error = EINVAL;
            else error = herdr_worker_pane_prepare_native(image.UTF8String, logicalPID, args, directory.fileSystemRepresentation,
                handle.fileDescriptor, values, descriptors, handles.count, &fd, &errfd, &_pane);
        } else if (!error) error = herdr_worker_pane_prepare_registered_with_capabilities(image.UTF8String, logicalPID, args, directory.fileSystemRepresentation,
            handle.fileDescriptor, values, descriptors, handles.count, metadata, metadataSize,
            executable && !fork ? executable.fileDescriptor : -1, &fd, &errfd, &_pane);
        if (!error && fork) {
            error = herdr_worker_pane_hold_indexed_fork(_pane, fork, releaseFork);
            if (!error) fork = NULL;
            else {
                herdr_pane_release(_pane);
                _pane = NULL;
                close(fd);
                close(errfd);
            }
        }
        if (fork) releaseFork(fork);
    }
    free(args);
    free(values);
    if (error) { if (scoped) [directory stopAccessingSecurityScopedResource]; }
    else {
        if (scoped) _directories = [NSMutableArray arrayWithObject:directory];
        _request = request;
        _guestJobControl = !setup && ([image isEqualToString:@"wasm-jsc"] ||
            [image isEqualToString:@"wasm-aot"] || [image isEqualToString:@"wasmkit"]);
        if (setup) {
            pthread_mutex_lock(&nativeSignalLock);
            [setup getBytes:&nativeSignals length:sizeof(nativeSignals)];
            nativeSignalSetup = YES;
            sigemptyset(&pendingNativeSignals);
            pthread_mutex_unlock(&nativeSignalLock);
        }
    }
    NSFileHandle *output = error ? nil : [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
    NSFileHandle *errors = error ? nil : [[NSFileHandle alloc] initWithFileDescriptor:errfd closeOnDealloc:YES];
    reply(error, output, errors, getpid());
}
- (void)preparePaneV1:(NSUUID *)request command:(NSString *)command cwd:(NSData *)cwd home:(NSData *)home documents:(NSData *)documents probe:(NSString *)probe env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separateStderr reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply {
    if (_pane) { reply(EBUSY, nil, nil, getpid()); return; }
    [self installBrokerConnection];
    if (!request || !cwd || !home || !documents || !probe) { reply(EINVAL, nil, nil, getpid()); return; }
    // Resolve the host's ephemeral grants explicitly and retain them for this
    // pane, including HOME for shared command configuration and authentication.
    _directories = [NSMutableArray array];
    NSURL *directory = nil;
    NSURL *documentsURL = nil;
    NSMutableArray<NSURL *> *resolved = [NSMutableArray array];
    unsigned index = 0;
    NSLog(@"Herdr worker sandbox: real_pid=%d own_home=%@", getpid(), NSHomeDirectory());
    for (NSData *bookmark in @[home, documents, cwd]) {
        NSError *failure = nil;
        BOOL stale = NO;
        NSURL *url = [NSURL URLByResolvingBookmarkData:bookmark
            options:NSURLBookmarkResolutionWithoutUI | NSURLBookmarkResolutionWithoutImplicitStartAccessing
            relativeToURL:nil bookmarkDataIsStale:&stale error:&failure];
        if (!url) {
            NSLog(@"Herdr worker directory bookmark failed: %@", failure);
            [self releasePane];
            reply([failure.domain isEqualToString:NSPOSIXErrorDomain] ? (int)failure.code : EIO, nil, nil, getpid());
            return;
        }
        BOOL scoped = [url startAccessingSecurityScopedResource];
        if (scoped) [_directories addObject:url];
        NSLog(@"Herdr worker directory: index=%u url=%@ stale=%d scoped=%d", index, url.path, stale, scoped);
        [resolved addObject:url];
        if (index == 1) documentsURL = url;
        index++;
        directory = url;
    }
    int readError = 0;
    for (NSURL *url in resolved) {
        int code = check_directory(url);
        NSLog(@"Herdr worker directory capability: url=%@ read_error=%d", url.path, code);
        if (code && !readError) readError = code;
    }
    if (readError) { [self releasePane]; reply(readError, nil, nil, getpid()); return; }
    int capabilityError = check_documents_write(documentsURL, probe);
    NSLog(@"Herdr worker Documents capability: real_pid=%d read_write_error=%d", getpid(), capabilityError);
    if (capabilityError) { [self releasePane]; reply(capabilityError, nil, nil, getpid()); return; }
    // ios_system globals are private to this extension. The adapter keeps its
    // original dedicated pthread and stream ownership/cleanup barrier.
    NSString *temporaryDirectory = NSTemporaryDirectory();
    if (!temporaryDirectory.length) { [self releasePane]; reply(EIO, nil, nil, getpid()); return; }
    // The host's directory bookmark does not grant its tmp directory. Keep the
    // extension's stock Foundation/libc temp domain in both environment views.
    NSMutableArray<NSString *> *environment = [NSMutableArray arrayWithCapacity:env.count + 3];
    for (NSString *value in env)
        if (![value hasPrefix:@"HERDR_WORKER_PID="] && ![value hasPrefix:@"TMPDIR="] && ![value hasPrefix:@"HOME="] &&
            ![value hasPrefix:@"ASHELL_WORKER_PID="] && ![value hasPrefix:@"ASHELL_WORKER_ROOT_PID="]) [environment addObject:value];
    [environment addObject:[@"TMPDIR=" stringByAppendingString:temporaryDirectory]];
    // A home-root bookmark can resolve relative to the extension's own home.
    // Documents retains the host path; nested spawns need that same host HOME.
    [environment addObject:[@"HOME=" stringByAppendingString:documentsURL.URLByDeletingLastPathComponent.path]];
    // Dash imports libc environ when it initializes its own variable table.
    [environment addObject:[NSString stringWithFormat:@"ASHELL_WORKER_PID=%d", getpid()]];
    [environment addObject:[NSString stringWithFormat:@"HERDR_WORKER_PID=%d", getpid()]];
    env = environment;
    initializeEnvironment();
    replaceCommand(@"clear", @"clear", true);
    replaceCommand(@"term", @"ashell_term", true);
    // This process owns exactly one shell. Native Rust clients enumerate libc's
    // environment as well as ios_system's forked command environment.
    for (NSString *value in env) {
        NSRange separator = [value rangeOfString:@"="];
        if (separator.location == NSNotFound || separator.location == 0) { [self releasePane]; reply(EINVAL, nil, nil, getpid()); return; }
        if (setenv([value substringToIndex:separator.location].UTF8String,
                   [value substringFromIndex:separator.location + 1].UTF8String, 1)) { int error = errno; [self releasePane]; reply(error, nil, nil, getpid()); return; }
    }
    // Match stock SceneDelegate before libedit decodes Unicode or measures it.
    if (setenv("LC_CTYPE", "UTF-8", 1)) { int error = errno; [self releasePane]; reply(error, nil, nil, getpid()); return; }
    const char *locale = setlocale(LC_CTYPE, "UTF-8");
    if (!locale) { [self releasePane]; reply(EINVAL, nil, nil, getpid()); return; }
    NSLog(@"Herdr worker locale: real_pid=%d ctype=%s", getpid(), locale);
    BOOL interactivePane = tty && !separateStderr && [env containsObject:@"HERDR_IOS_PTY=1"];
    // Image ownership and command lookup do not depend on the pane transport.
    if (interactivePane) {
        replaceCommand(@"wasm", @"herdr_pane_wasm", false);
        replaceCommand(@"wasmkit", @"herdr_pane_wasmkit", false);
    }
    const char **values = calloc(env.count + 5, sizeof(char *));
    if (!values) { [self releasePane]; reply(ENOMEM, nil, nil, getpid()); return; }
    for (NSUInteger i = 0; i < env.count; i++)
        values[i] = [env[i] hasPrefix:@"HERDR_IOS_PTY="] ? (interactivePane ? "HERDR_IOS_PTY=1" : "HERDR_IOS_PTY=0") :
            [env[i] hasPrefix:@"LC_CTYPE="] ? "LC_CTYPE=UTF-8" : env[i].UTF8String;
    NSString *identity = [NSString stringWithFormat:@"HERDR_WORKER_PID=%d", getpid()];
    values[env.count] = identity.UTF8String;
    values[env.count + 1] = "LC_CTYPE=UTF-8";
    values[env.count + 2] = "ASHELL_IOS_SOCKET_INPUT=1";
    NSString *spawnIdentity = [NSString stringWithFormat:@"ASHELL_WORKER_PID=%d", getpid()];
    values[env.count + 3] = spawnIdentity.UTF8String;
    int fd = -1;
    herdr_pane_options options = {.size = sizeof(options), .tty = tty, .separate_stderr = separateStderr};
    int error = herdr_worker_pane_prepare(command.UTF8String, directory.path.UTF8String, cols, rows, values, &options, &fd, &_pane);
    free(values);
    if (error) [self releasePane];
    else _request = request;
    NSFileHandle *handle = error ? nil : [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
    NSFileHandle *errorHandle = !error && options.stderr_fd >= 0 ? [[NSFileHandle alloc] initWithFileDescriptor:options.stderr_fd closeOnDealloc:YES] : nil;
    reply(error, handle, errorHandle, getpid());
}
static int set_hangup_ignored(BOOL ignored) {
    struct sigaction action = { .sa_handler = ignored ? SIG_IGN : SIG_DFL };
    sigemptyset(&action.sa_mask);
    return sigaction(SIGHUP, &action, NULL) == 0 ? 0 : errno;
}
- (void)bindBrokerEndpointV2:(NSUUID *)request endpoint:(NSXPCListenerEndpoint *)endpoint mask:(int)mask priority:(NSNumber *)priority ignoreHup:(BOOL)ignoreHup reply:(void (^)(int))reply {
    int error = 0;
    @synchronized (self) {
        if (!_pane || ![_request isEqual:request]) error = ESRCH;
        else if (!endpoint) error = EINVAL;
        else if (_attachment) error = EALREADY;
        else if (priority && setpriority(PRIO_PROCESS, 0, priority.intValue)) error = errno;
        else if ((error = set_hangup_ignored(ignoreHup))) { /* Do not commit the lease. */ }
        else {
            umask((mode_t)mask);
            _attachment = [BrokerAttachment new];
            _attachment.endpoint = endpoint;
            @synchronized (BrokerAttachment.class) {
                boundBroker = _attachment;
                atomic_store(&logicalWorkerPID, 0);
            }
        }
    }
    reply(error);
}
- (void)processResourceV1:(NSUUID *)request operation:(int)operation value:(int)value reply:(void (^)(int))reply {
    int result = -ESRCH;
    @synchronized (self) {
        if (_pane && [_request isEqual:request]) {
            switch (operation) {
                case HERDR_PROCESS_UMASK:
                    umask((mode_t)value);
                    result = 0;
                    break;
                case HERDR_PROCESS_GETPRIORITY:
                    errno = 0;
                    result = getpriority(PRIO_PROCESS, 0);
                    result = errno ? -errno : result + HERDR_PRIORITY_BIAS;
                    break;
                case HERDR_PROCESS_SETPRIORITY:
                    result = setpriority(PRIO_PROCESS, 0, value) == 0 ? 0 : -errno;
                    break;
                case HERDR_PROCESS_IGNORE_HUP:
                    result = -set_hangup_ignored(value != 0);
                    break;
                default: result = -EINVAL;
            }
        }
    }
    reply(result);
}
- (void)copyLogicalTerminalV1:(NSUUID *)request reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply {
    int input = -1, output = -1;
    int error;
    @synchronized (self) {
        error = [_request isEqual:request] ? herdr_worker_pane_copy_logical_terminal(_pane, &input, &output) : ESRCH;
    }
    reply(error, input < 0 ? nil : [[NSFileHandle alloc] initWithFileDescriptor:input closeOnDealloc:YES],
        output < 0 ? nil : [[NSFileHandle alloc] initWithFileDescriptor:output closeOnDealloc:YES]);
}
- (void)commitPaneV1:(NSUUID *)request reply:(void (^)(int))reply {
    int error;
    @synchronized (self) { error = _pane && [_request isEqual:request] ? herdr_worker_pane_commit(_pane) : ESRCH; }
    reply(error);
}
- (void)commitTrackedPaneV1:(NSUUID *)request completion:(NSFileHandle *)writer reply:(void (^)(int))reply {
    BOOL prepared;
    @synchronized (self) { prepared = _pane && [_request isEqual:request]; }
    NSXPCConnection *connection = NSXPCConnection.currentConnection;
    if (!prepared || !connection) { reply(ESRCH); return; }
    if (!writer) { reply(EPROTO); return; }
    int fd = fcntl(writer.fileDescriptor, F_DUPFD_CLOEXEC, 0);
    if (fd < 0) { reply(errno); return; }
    int kind, noSignal = 1;
    socklen_t length = sizeof(kind);
    struct sockaddr_storage peer;
    socklen_t peerLength = sizeof(peer);
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &kind, &length) || kind != SOCK_DGRAM ||
        getpeername(fd, (struct sockaddr *)&peer, &peerLength) || peer.ss_family != AF_UNIX ||
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, sizeof(noSignal))) {
        close(fd);
        reply(EPROTO);
        return;
    }
    // Return to the connection's queue before the reverse request completes.
    // Guest effects cannot start until the host owning this lease records the claim.
    id<HerdrSpawnBrokerWire> broker = [connection remoteObjectProxyWithErrorHandler:^(NSError *failure) { close(fd); reply(EPIPE); }];
    [broker claimPaneCommitV1:request reply:^(int error) {
        if (error) { close(fd); reply(error); return; }
        @synchronized (self) {
            // The runner consumes the fd even for an already committed pane.
            error = herdr_worker_pane_commit_reporting([_request isEqual:request] ? _pane : NULL, fd);
        }
        reply(error);
    }];
}
- (void)poll:(void (^)(int, int))reply {
    [self pollUsage:^(int result, int status, NSData *usage) { reply(result, status); }];
}
- (void)pollUsage:(void (^)(int, int, NSData *))reply {
    int status = 0;
    int available = 0;
    struct rusage usage;
    int result = _pane ? herdr_pane_poll_usage(_pane, &status, &usage, &available) : -ESRCH;
    reply(result, status, result == 1 && available ? [NSData dataWithBytes:&usage length:sizeof(usage)] : nil);
}
- (void)resize:(unsigned)cols rows:(unsigned)rows reply:(void (^)(int))reply {
    reply(_pane ? herdr_pane_resize(_pane, cols, rows) : ESRCH);
}
- (void)closeInput:(void (^)(int))reply { reply(_pane ? herdr_pane_close_stdin(_pane) : ESRCH); }
- (void)interrupt:(void (^)(int))reply {
    // Stream-backed TUIs have no kernel termios state. ENOTSUP sends the ETX
    // byte through the existing host input path instead of cancelling a thread.
    if (atomic_load(&interactive_input)) { reply(ENOTSUP); return; }
    reply(_pane ? herdr_pane_interrupt(_pane) : ESRCH);
}
- (void)state:(void (^)(int, NSString *, int))reply {
    char command[1024] = {0};
    int pid = getpid();
    int error = _pane ? herdr_pane_state(_pane, command, sizeof(command), &pid) : ESRCH;
    reply(error, error ? @"" : [NSString stringWithUTF8String:command], pid);
}
- (void)releasePane {
    void *pane;
    NSArray<NSURL *> *directories;
    BrokerAttachment *attachment;
    __attribute__((objc_precise_lifetime)) NSDictionary *retiredChildren;
    @synchronized (self) {
        attachment = _attachment;
        _attachment = nil;
        @synchronized (BrokerAttachment.class) {
            if (boundBroker == attachment) boundBroker = nil;
            retiredChildren = nativeChildren;
            nativeChildren = nil;
            spawnBroker = nil;
            atomic_store(&logicalWorkerPID, 0);
        }
        pane = _pane;
        _pane = NULL;
        _request = nil;
        _guestJobControl = NO;
        pthread_mutex_lock(&guestJobLock);
        guestJobRequested = guestJobParked = NO;
        pthread_cond_broadcast(&guestJobResume);
        pthread_mutex_unlock(&guestJobLock);
        directories = _directories;
        _directories = nil;
    }
    (void)retiredChildren;
    [attachment close];
    if (pane) herdr_pane_release(pane);
    pthread_mutex_lock(&nativeSignalLock);
    nativeSignalSetup = NO;
    sigemptyset(&pendingNativeSignals);
    wasiSignalInterest = wasiSignalPending = 0;
    pthread_mutex_unlock(&nativeSignalLock);
    for (NSURL *directory in directories) [directory stopAccessingSecurityScopedResource];
}
- (void)guestJobControlV1:(NSUUID *)request signal:(int)signal reply:(void (^)(int, BOOL))reply {
    BOOL parked;
    @synchronized (self) {
        if (!_pane || ![_request isEqual:request]) { reply(ESRCH, NO); return; }
        if (!_guestJobControl) { reply(ENOTSUP, NO); return; }
        if (signal != 0 && signal != SIGSTOP && signal != SIGCONT) { reply(EINVAL, NO); return; }
        pthread_mutex_lock(&guestJobLock);
        parked = guestJobParked;
        if (signal == SIGSTOP) guestJobRequested = YES;
        else if (signal == SIGCONT) {
            guestJobRequested = guestJobParked = NO;
            pthread_cond_broadcast(&guestJobResume);
        }
        pthread_mutex_unlock(&guestJobLock);
    }
    reply(0, parked);
}
- (void)signalPaneV1:(NSUUID *)request signal:(int)signal reply:(void (^)(int))reply {
    if (!_pane || ![_request isEqual:request]) { reply(ESRCH); return; }
    if (signal < 0 || signal >= NSIG) { reply(EINVAL); return; }
    if (signal == SIGSTOP || signal == SIGTSTP || signal == SIGTTIN || signal == SIGTTOU) { reply(ENOTSUP); return; }
    // A subscribed guest executes its own handler at a computation safepoint.
    // The broker still uses the native path for unsubscribed or fatal signals.
    unsigned bit = wasi_signal_bit(signal);
    pthread_mutex_lock(&nativeSignalLock);
    BOOL queued = (wasiSignalInterest & bit) != 0;
    if (queued) wasiSignalPending |= bit;
    pthread_mutex_unlock(&nativeSignalLock);
    if (!queued && (signal == SIGINT || signal == SIGHUP)) {
        int foreground = herdr_worker_pane_signal_foreground(_pane, signal);
        // A shell without an active command still needs the usual hangup.
        if (foreground != ENOTSUP && !(signal == SIGHUP && foreground == ESRCH)) {
            reply(foreground);
            return;
        }
    }
    // The broker selected this exact lease. The extension signals itself, so
    // no Darwin PID or group from the guest ever becomes a kill target.
    reply(0);
    if (signal && !queued) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        pthread_mutex_lock(&nativeSignalLock);
        BOOL handled = nativeSignalSetup && signal != SIGKILL;
        if (handled) {
            if (nativeCommandThread) pthread_kill(nativeCommandThread, signal);
            else sigaddset(&pendingNativeSignals, signal);
        }
        pthread_mutex_unlock(&nativeSignalLock);
        if (!handled) signal_executor(signal);
    });
}
- (void)terminate:(void (^)(void))reply {
    // AppExtensionProcess.invalidate releases the host's assertion but permits
    // process reuse. End this dedicated worker even if its command ignores EOF.
    // ios_system interposes exit/_exit; SIGKILL reaches the OS process directly.
    // Do not acknowledge before death: the host's synchronous XPC call returns
    // through its error handler only after the old worker can no longer run.
    signal_executor(SIGKILL);
}
- (void)dealloc { [self releasePane]; }
@end

NSObject<HerdrPaneWire> *herdr_worker_service(void) { return [PaneService new]; }
