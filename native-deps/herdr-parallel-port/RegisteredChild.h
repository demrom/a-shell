#ifndef HERDR_REGISTERED_CHILD_H
#define HERDR_REGISTERED_CHILD_H

#import "PaneWire.h"

// Client for the registered lane. The proxy provider must stay
// bound to one broker scope and may reconnect within that scope. Not for use
// on the UI actor. Calls on a client are serialized by its owner.
@interface HerdrRegisteredChild : NSObject
- (int)commit:(pid_t *)pid;
- (int)reap:(int *)status;
- (int)reap:(int *)status usage:(struct rusage *)usage available:(int *)available;
- (int)peek;
@end
HerdrRegisteredChild *herdr_prepare_registered_child(id<HerdrSpawnBrokerWire> (^proxy)(void),
    const char *image, const char *const *argv, int cwd, int executable, const char *const *envp,
    const herdr_process_descriptor *descriptors, size_t count, const void *metadata, size_t size, NSFileHandle *continuation, int *error);

// Host lane: call off the UI actor. The job retains its broker scope; each
// handle must have a single serialized owner until release.
void *herdr_host_registered_scope(void);
// Prevent new preparation and revoke any unclaimed job synchronously. Executor
// teardown is asynchronous, so the app may retire a generation from the UI.
void herdr_host_retire_registered_scope(void *scope);
void herdr_host_release_registered_scope(void *scope);
int herdr_host_prepare_registered_child(void *scope, const char *image, const char *const *argv, int cwd, int executable,
    const char *const *envp, const herdr_process_descriptor *descriptors, size_t count, const void *metadata, size_t size, void **out);
// Host-owned checkpoint only. Guest producers must use an authenticated
// parent lease rather than this entry point.
int herdr_host_prepare_indexed_fork(void *scope, const char *const *argv, int cwd, int executable, int continuation,
    const char *const *envp, const herdr_process_descriptor *descriptors, size_t count, const void *metadata, size_t size, void **out);
int herdr_host_prepare_indexed_jsc_fork(void *scope, const char *const *argv, int cwd, int executable, int continuation,
    const char *const *envp, const herdr_process_descriptor *descriptors, size_t count, const void *metadata, size_t size, void **out);
// Prepare a native image for the current host root, not a new child PID.
int herdr_host_prepare_native_exec(void *scope, const char *image, const char *const *argv, int cwd,
    const char *const *envp, const int streams[3], void **out);
int herdr_host_commit_registered_child(void *handle, pid_t *pid);
int herdr_host_reap_registered_child(void *handle, int *status);
int herdr_host_peek_registered_child(void *handle);
void herdr_host_release_registered_child(void *handle);

#ifdef HERDR_REGISTERED_CHILD_IMPLEMENTATION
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
- (int)reap:(int *)status usage:(struct rusage *)usage available:(int *)available {
    if (!usage) return [self reap:status];
    if (!available) return -EINVAL;
    *available = 0;
    if (!_pid) return -ECHILD;
    __block int result = -EPIPE;
    [_proxy() reapPidUsageV1:_pid reply:^(int value, int packed, NSData *data) {
        result = value;
        if (value != 1) return;
        *status = packed;
        if (data.length == sizeof(*usage)) {
            [data getBytes:usage length:sizeof(*usage)];
            *available = 1;
        }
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

typedef void (^HerdrPrepareLocalNative)(NSUUID *, NSString *, NSArray<NSString *> *, NSFileHandle *,
    NSArray<NSString *> *, NSArray<NSFileHandle *> *, NSData *, void (^)(int, NSFileHandle *, NSFileHandle *));

static HerdrRegisteredChild *prepare_registered_child(id<HerdrSpawnBrokerWire> (^proxy)(void),
    const char *image, const char *const *argv, int cwd, int executable, const char *const *envp,
    const herdr_process_descriptor *descriptors, size_t count, const void *metadata, size_t size,
    NSFileHandle *continuation, NSData *setup, NSData *nativeSetup, HerdrPrepareLocalNative localNative, int *error) {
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
    void (^reply)(int, NSFileHandle *, NSFileHandle *) = ^(int code, NSFileHandle *stream, NSFileHandle *stderrStream) {
        result = code;
        child.output = stream;
        child.errors = stderrStream;
    };
    if (localNative) {
        localNative(child.request, name, arguments, directory, environment, handles, slots, reply);
    } else if (nativeSetup) {
        [proxy() prepareNativeChildV1:child.request image:name argv:arguments cwd:directory env:environment handles:handles
                                slots:slots setup:nativeSetup reply:reply];
    } else if (setup) {
        [proxy() prepareWASIChildV1:child.request image:name argv:arguments cwd:directory env:environment handles:handles
                              slots:slots executable:openedImage setup:setup reply:reply];
    } else {
        [proxy() prepareRegisteredChildV2:child.request image:name argv:arguments cwd:directory env:environment handles:handles
                                     slots:slots executable:openedImage continuation:continuation reply:reply];
    }
    if (!result && (!child.output || !child.errors)) result = EPROTO;
    if (result == EALREADY) child.request = nil; // This token was never ours.
    *error = result;
    return result ? nil : child;
}

HerdrRegisteredChild *herdr_prepare_registered_child(id<HerdrSpawnBrokerWire> (^proxy)(void),
    const char *image, const char *const *argv, int cwd, int executable, const char *const *envp,
    const herdr_process_descriptor *descriptors, size_t count, const void *metadata, size_t size, NSFileHandle *continuation, int *error) {
    return prepare_registered_child(proxy, image, argv, cwd, executable, envp, descriptors, count, metadata, size, continuation, nil, nil, nil, error);
}

#endif
#endif
