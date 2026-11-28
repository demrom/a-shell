#import "PaneWire.h"
#import "ios_system/ios_system.h"
#include "herdr_pane.h"
#include <unistd.h>
#include <stdlib.h>
#include <stdatomic.h>
#include <dirent.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <locale.h>
#include <signal.h>
#include <sys/socket.h>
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

static id<HerdrSpawnBrokerWire> spawnBroker;
static BrokerAttachment *boundBroker;

@interface HerdrRegisteredChild ()
@property(nonatomic, copy) id<HerdrSpawnBrokerWire> (^proxy)(void);
@property(nonatomic, strong) NSUUID *request;
@property(nonatomic, strong) NSFileHandle *output;
@property(nonatomic, strong) NSFileHandle *errors;
@property(nonatomic) pid_t pid;
@end

@implementation HerdrRegisteredChild
- (void)dealloc {
    if (_request) [_proxy() releaseChild:_request.UUIDString];
}
- (int)commit:(pid_t *)pid {
    if (!pid) return EINVAL;
    *pid = _pid;
    if (_pid) return 0;
    __block int admitted = -1;
    [_proxy() commitChildV1:_request reply:^(int code) { admitted = code; }];
    // Only the broker receipt proves which logical PID can be returned. Use
    // a fresh proxy so an interrupted reply does not look like a failed launch.
    __block int received = -1, state = 0;
    __block pid_t logicalPID = 0;
    [_proxy() childAdmissionV1:_request reply:^(int code, int decision, pid_t value) {
        received = code;
        state = decision;
        logicalPID = value;
    }];
    if (received == 0 && state == HerdrChildCommitted) {
        if (logicalPID < 128) return EPROTO;
        *pid = _pid = logicalPID;
        return 0;
    }
    if (received > 0) return received;
    return admitted > 0 ? admitted : EINPROGRESS;
}
- (int)reap:(int *)status {
    if (!status) return -EINVAL;
    if (!_pid) return -ECHILD;
    __block int result = -EPIPE;
    [_proxy() reapPidV1:_pid reply:^(int value, int packed) {
        result = value;
        if (value == 1) *status = packed;
    }];
    return result;
}
- (int)peek {
    if (!_pid) return -ECHILD;
    __block int result = -EPIPE;
    [_proxy() pollChild:_request.UUIDString reply:^(int value, int status) { result = value; }];
    return result;
}
@end

static NSArray<NSString *> *registered_vector(const char *const *values, BOOL environment, int *error) {
    NSMutableArray<NSString *> *result = [NSMutableArray new];
    size_t total = 0;
    for (size_t i = 0; values && values[i]; i++) {
        size_t length = strnlen(values[i], 256 * 1024);
        if (i == 1024 || length == 256 * 1024 || (total += length + 1) > 256 * 1024) {
            *error = E2BIG;
            return nil;
        }
        NSString *entry = [[NSString alloc] initWithBytes:values[i] length:length encoding:NSUTF8StringEncoding];
        if (!entry) { *error = EILSEQ; return nil; }
        [result addObject:entry];
    }
    *error = herdr_check_process_vector(result, environment);
    return *error ? nil : result;
}

HerdrRegisteredChild *herdr_prepare_registered_child(id<HerdrSpawnBrokerWire> (^proxy)(void),
    const char *image, const char *const *argv, int cwd, int executable, const char *const *envp,
    const herdr_process_descriptor *descriptors, size_t count, const void *metadata, size_t size, int *error) {
    if (!error) return nil;
    *error = EINVAL;
    if (!proxy || !image || !*image || (count && !descriptors) || (size && !metadata)) return nil;
    if (count > HERDR_PROCESS_DESCRIPTOR_LIMIT || size > HERDR_PROCESS_DIRECTORY_METADATA_LIMIT) {
        *error = E2BIG;
        return nil;
    }
    const char *images[] = {image, NULL};
    NSString *name = [registered_vector(images, NO, error) firstObject];
    if (!name) return nil;
    NSArray<NSString *> *arguments = registered_vector(argv, NO, error);
    if (!arguments) return nil;
    NSArray<NSString *> *environment = registered_vector(envp, YES, error);
    if (!environment) return nil;
    struct stat attributes;
    if (fstat(cwd, &attributes)) { *error = errno; return nil; }
    if (!S_ISDIR(attributes.st_mode)) { *error = ENOTDIR; return nil; }
    NSFileHandle *openedImage = nil;
    if (executable != -1) {
        if ((*error = herdr_check_process_executable(executable))) return nil;
        int copy = fcntl(executable, F_DUPFD_CLOEXEC, 0);
        if (copy < 0) { *error = errno; return nil; }
        openedImage = [[NSFileHandle alloc] initWithFileDescriptor:copy closeOnDealloc:YES];
    }
    if (size && (*error = herdr_validate_directory_metadata(descriptors, count, metadata, size, true, NULL, NULL))) return nil;
    herdr_process_descriptor copies[HERDR_PROCESS_DESCRIPTOR_LIMIT];
    *error = herdr_copy_process_descriptors(descriptors, count, copies);
    if (*error) return nil;
    NSMutableArray<NSFileHandle *> *handles = [NSMutableArray arrayWithCapacity:count];
    NSMutableData *slots = [NSMutableData dataWithCapacity:count * sizeof(herdr_process_slot) + size];
    for (size_t i = 0; i < count; i++) {
        [handles addObject:[[NSFileHandle alloc] initWithFileDescriptor:copies[i].fd closeOnDealloc:YES]];
        const herdr_process_slot slot = {copies[i].slot, copies[i].flags};
        [slots appendBytes:&slot length:sizeof(slot)];
    }
    if (size) [slots appendBytes:metadata length:size];
    int directoryCopy = fcntl(cwd, F_DUPFD_CLOEXEC, 0);
    if (directoryCopy < 0) { *error = errno; return nil; }
    NSFileHandle *directory = [[NSFileHandle alloc] initWithFileDescriptor:directoryCopy closeOnDealloc:YES];
    HerdrRegisteredChild *child = [HerdrRegisteredChild new];
    child.proxy = proxy;
    child.request = NSUUID.UUID;
    __block int result = EPIPE;
    [proxy() prepareRegisteredChildV1:child.request image:name argv:arguments cwd:directory env:environment handles:handles
                                slots:slots executable:openedImage reply:^(int code, NSFileHandle *stream, NSFileHandle *stderrStream) {
        result = code;
        child.output = stream;
        child.errors = stderrStream;
    }];
    if (!result && (!child.output || !child.errors)) result = EPROTO;
    if (result == EALREADY) child.request = nil; // This token was never ours.
    *error = result;
    return result ? nil : child;
}

__attribute__((used, visibility("default")))
int herdr_worker_prepare_registered_child(const char *image, const char *const *argv, int cwd, int executable, const char *const *envp,
    const herdr_process_descriptor *descriptors, size_t count, const void *metadata, size_t size, void **out) {
    if (!out) return EINVAL;
    *out = NULL;
    @autoreleasepool {
        BrokerAttachment *attachment;
        id<HerdrSpawnBrokerWire> fallback;
        @synchronized (BrokerAttachment.class) { attachment = boundBroker; fallback = spawnBroker; }
        if (!attachment && !fallback) return ENOTSUP;
        int error;
        HerdrRegisteredChild *child = herdr_prepare_registered_child(^id<HerdrSpawnBrokerWire> {
            return attachment ? [attachment proxy] : fallback;
        }, image, argv, cwd, executable, envp, descriptors, count, metadata, size, &error);
        if (child) *out = (__bridge_retained void *)child;
        return error;
    }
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
    NSMutableArray<NSURL *> *_directories;
    BrokerAttachment *_attachment;
}
- (void)installBrokerConnection {
    NSXPCConnection *connection = NSXPCConnection.currentConnection;
    connection.remoteObjectInterface = herdr_spawn_broker_wire_interface();
    @synchronized (BrokerAttachment.class) {
        spawnBroker = [connection synchronousRemoteObjectProxyWithErrorHandler:^(NSError *failure) {
            NSLog(@"Herdr worker spawn broker disconnected: %@", failure);
        }];
    }
}
- (int)registerHeldWasmKit {
    // The normal registry names this embedded framework. The parked lane
    // only accepts resolved entries, so load the fixed interpreter before
    // registering its entry; never use a supplied image path with dlopen.
    static dispatch_once_t once;
    static int result = ENOTSUP;
    dispatch_once(&once, ^{
        void *image = dlopen("@rpath/WasmKitCommand.framework/WasmKitCommand", RTLD_NOW | RTLD_GLOBAL);
        if (!image || !dlsym(image, "wasmkit")) {
            NSLog(@"Herdr held WASI launcher unavailable: %s", dlerror() ?: "missing entry");
            if (image) dlclose(image);
            return;
        }
        replaceCommand(@"wasmkit", @"wasmkit", false);
        result = 0; // Hold the interpreter for the lifetime of this worker.
    });
    return result;
}
- (void)prepareRegisteredPaneV1:(NSUUID *)request image:(NSString *)image pid:(pid_t)logicalPID argv:(NSArray<NSString *> *)argv cwd:(NSData *)cwd directory:(NSFileHandle *)handle env:(NSArray<NSString *> *)env handles:(NSArray<NSFileHandle *> *)handles slots:(NSData *)slots executable:(NSFileHandle *)executable reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply {
    if (_pane) { reply(EBUSY, nil, nil, getpid()); return; }
    int error = request && cwd && image.length && logicalPID > 0 ? herdr_check_process_vector(@[image], NO) : EINVAL;
    if (!error) error = herdr_check_process_vector(argv, NO);
    if (!error) error = herdr_check_process_vector(env, YES);
    struct stat inherited;
    if (!error) error = herdr_directory_identity(handle, &inherited);
    if (!error && executable) error = herdr_check_process_executable(executable.fileDescriptor);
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
        if (executable && [image isEqualToString:@"wasmkit"]) error = [self registerHeldWasmKit];
        if (!error) error = herdr_worker_pane_prepare_registered_with_capabilities(image.UTF8String, logicalPID, args, directory.fileSystemRepresentation,
            handle.fileDescriptor, values, descriptors, handles.count, metadata, metadataSize,
            executable ? executable.fileDescriptor : -1, &fd, &errfd, &_pane);
    }
    free(args);
    free(values);
    if (error) { if (scoped) [directory stopAccessingSecurityScopedResource]; }
    else {
        if (scoped) _directories = [NSMutableArray arrayWithObject:directory];
        _request = request;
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
    // The physical device has no kernel tty. Use the same socket-backed route
    // on Simulator so its acceptance cannot pass through a desktop-only PTY.
    if (setenv("HERDR_IOS_PTY", "0", 1)) { int error = errno; [self releasePane]; reply(error, nil, nil, getpid()); return; }
    const char **values = calloc(env.count + 5, sizeof(char *));
    if (!values) { [self releasePane]; reply(ENOMEM, nil, nil, getpid()); return; }
    for (NSUInteger i = 0; i < env.count; i++)
        values[i] = [env[i] hasPrefix:@"HERDR_IOS_PTY="] ? "HERDR_IOS_PTY=0" :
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
- (void)bindBrokerEndpointV1:(NSUUID *)request endpoint:(NSXPCListenerEndpoint *)endpoint reply:(void (^)(int))reply {
    int error = 0;
    @synchronized (self) {
        if (!_pane || ![_request isEqual:request]) error = ESRCH;
        else if (!endpoint) error = EINVAL;
        else if (_attachment) error = EALREADY;
        else {
            _attachment = [BrokerAttachment new];
            _attachment.endpoint = endpoint;
            @synchronized (BrokerAttachment.class) { boundBroker = _attachment; }
        }
    }
    reply(error);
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
    @synchronized (self) {
        attachment = _attachment;
        _attachment = nil;
        @synchronized (BrokerAttachment.class) { if (boundBroker == attachment) boundBroker = nil; }
        pane = _pane;
        _pane = NULL;
        _request = nil;
        directories = _directories;
        _directories = nil;
    }
    [attachment close];
    if (pane) herdr_pane_release(pane);
    for (NSURL *directory in directories) [directory stopAccessingSecurityScopedResource];
}
- (void)terminate:(void (^)(void))reply {
    // AppExtensionProcess.invalidate releases the host's assertion but permits
    // process reuse. End this dedicated worker even if its command ignores EOF.
    // ios_system interposes exit/_exit; SIGKILL reaches the OS process directly.
    // Do not acknowledge before death: the host's synchronous XPC call returns
    // through its error handler only after the old worker can no longer run.
    kill(getpid(), SIGKILL);
}
- (void)dealloc { [self releasePane]; }
@end

NSObject<HerdrPaneWire> *herdr_worker_service(void) { return [PaneService new]; }
