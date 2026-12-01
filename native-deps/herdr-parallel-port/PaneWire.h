#import <Foundation/Foundation.h>
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "../herdr-host-bridge/native-pane/ProcessCapabilities.h"

static inline int herdr_copy_pane_channels(NSFileHandle *output, NSFileHandle *errors,
                                           BOOL separate, int *fd, int *err_fd) {
    if (!output || (separate && !errors)) return EPROTO;
    herdr_process_descriptor source[] = {{output.fileDescriptor, 0, FD_CLOEXEC},
                                         {errors ? errors.fileDescriptor : -1, 2, FD_CLOEXEC}};
    herdr_process_descriptor destination[2];
    int error = herdr_copy_process_descriptors(source, errors ? 2 : 1, destination);
    if (error) return error;
    *fd = destination[0].fd;
    *err_fd = errors ? destination[1].fd : -1;
    return 0;
}

// The registered-image lane accepts bounded UTF-8 vectors without embedded NULs.
static inline int herdr_check_process_vector(NSArray<NSString *> *values, BOOL environment) {
    if (!values || (!environment && !values.count)) return EINVAL;
    if (values.count > 1024) return E2BIG;
    size_t total = 0;
    for (id entry in values) {
        if (![entry isKindOfClass:NSString.class]) return EPROTO;
        const char *bytes = [entry UTF8String];
        if (!bytes) return EILSEQ;
        size_t length = strlen(bytes);
        if (length != [entry lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) return EINVAL;
        if (length >= 256 * 1024 || (total += length + 1) > 256 * 1024) return E2BIG;
        if (environment && (!strchr(bytes, '=') || bytes[0] == '=')) return EINVAL;
    }
    return 0;
}

static inline int herdr_directory_identity(NSFileHandle *directory, struct stat *identity) {
    if (!directory) return EINVAL;
    if (fstat(directory.fileDescriptor, identity)) return errno;
    return S_ISDIR(identity->st_mode) ? 0 : ENOTDIR;
}

// Only metadata crosses as bytes. The actual capabilities must be decoded as
// NSFileHandle and are borrowed by this validator until the worker duplicates them.
static inline int herdr_decode_process_descriptors(NSArray<NSFileHandle *> *handles, NSData *slots,
                                                   herdr_process_descriptor *descriptors) {
    if (!handles || !slots) return EINVAL;
    if (handles.count > HERDR_PROCESS_DESCRIPTOR_LIMIT) return E2BIG;
    NSUInteger base = handles.count * sizeof(herdr_process_slot);
    if (slots.length < base) return EINVAL;
    if (slots.length - base > HERDR_PROCESS_DIRECTORY_METADATA_LIMIT) return E2BIG;
    herdr_process_descriptor local[HERDR_PROCESS_DESCRIPTOR_LIMIT];
    herdr_process_descriptor *result = descriptors ?: local;
    int previous = -1;
    for (NSUInteger i = 0; i < handles.count; i++) {
        herdr_process_slot entry;
        [slots getBytes:&entry range:NSMakeRange(i * sizeof(entry), sizeof(entry))];
        if (entry.slot <= previous) return EINVAL;
        NSFileHandle *handle = handles[i];
        if (![handle isKindOfClass:NSFileHandle.class]) return EPROTO;
        herdr_process_descriptor received = {handle.fileDescriptor, entry.slot, entry.flags};
        int error = herdr_check_process_descriptor(received);
        if (error) return error;
        result[i] = received;
        previous = entry.slot;
    }
    if (slots.length == base) return 0;
    return herdr_validate_directory_metadata(result, handles.count, (const uint8_t *)slots.bytes + base,
                                             slots.length - base, true, NULL, NULL);
}

// One connection owns one real process and one existing native pane handle.
@protocol HerdrPaneWire
// The reply transfers the pane streams but does not start guest code. A commit
// is scoped to this connection and request; invalidation releases the pane.
- (void)preparePaneV1:(NSUUID *)request command:(NSString *)command cwd:(NSData *)cwd home:(NSData *)home documents:(NSData *)documents probe:(NSString *)probe env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separateStderr reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply;
- (void)prepareRegisteredPaneV2:(NSUUID *)request image:(NSString *)image pid:(pid_t)pid argv:(NSArray<NSString *> *)argv cwd:(NSData *)cwd directory:(NSFileHandle *)directory env:(NSArray<NSString *> *)env handles:(NSArray<NSFileHandle *> *)handles slots:(NSData *)slots executable:(NSFileHandle * _Nullable)executable continuation:(NSFileHandle * _Nullable)continuation reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply;
- (void)prepareNativePaneV1:(NSUUID *)request image:(NSString *)image pid:(pid_t)logicalPID argv:(NSArray<NSString *> *)argv cwd:(NSData *)cwd directory:(NSFileHandle *)directory env:(NSArray<NSString *> *)env handles:(NSArray<NSFileHandle *> *)handles slots:(NSData *)slots setup:(NSData *)setup reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply;
- (void)copyLogicalTerminalV1:(NSUUID *)request reply:(void (^)(int, NSFileHandle * _Nullable, NSFileHandle * _Nullable))reply;
- (void)bindBrokerEndpointV2:(NSUUID *)request endpoint:(NSXPCListenerEndpoint *)endpoint mask:(int)mask priority:(NSNumber *)priority ignoreHup:(BOOL)ignoreHup reply:(void (^)(int))reply;
- (void)processResourceV1:(NSUUID *)request operation:(int)operation value:(int)value reply:(void (^)(int))reply;
- (void)commitPaneV1:(NSUUID *)request reply:(void (^)(int))reply;
// Tracked dispatch requires the broker to record permission before guest code.
- (void)commitTrackedPaneV1:(NSUUID *)request completion:(NSFileHandle *)writer reply:(void (^)(int))reply;
- (void)poll:(void (^)(int, int))reply;
- (void)pollUsage:(void (^)(int, int, NSData *))reply;
- (void)resize:(unsigned)cols rows:(unsigned)rows reply:(void (^)(int))reply;
- (void)closeInput:(void (^)(int))reply;
- (void)interrupt:(void (^)(int))reply;
- (void)signalPaneV1:(NSUUID *)request signal:(int)signal reply:(void (^)(int))reply;
// Signal 0 observes; SIGSTOP queues; SIGCONT resumes. `parked` reports
// whether the guest had reached its checkpoint before this operation.
- (void)guestJobControlV1:(NSUUID *)request signal:(int)signal reply:(void (^)(int, BOOL))reply;
- (void)state:(void (^)(int, NSString *, int))reply;
- (void)releasePane;
// The worker exits instead of replying; synchronous callers observe XPC loss.
- (void)terminate:(void (^)(void))reply;
@end

NSObject<HerdrPaneWire> *herdr_worker_service(void);

enum { HerdrChildPrepared = 1, HerdrChildCommitted = 2 };
enum { HERDR_BROKER_REQUEST_LIMIT = 128 };

// A worker asks its owning host to allocate another isolated process.
@protocol HerdrSpawnBrokerWire
// Request IDs are single-use within this broker scope and are not credentials.
// Only the host may bind a replacement connection to an existing scope. It
// retains the receipt until releaseChild or destruction of the scope.
- (void)prepareChildV1:(NSUUID *)request command:(NSString *)command cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply;
- (void)prepareRegisteredChildV2:(NSUUID *)request image:(NSString *)image argv:(NSArray<NSString *> *)argv cwd:(NSFileHandle *)cwd env:(NSArray<NSString *> *)env handles:(NSArray<NSFileHandle *> *)handles slots:(NSData *)slots executable:(NSFileHandle * _Nullable)executable continuation:(NSFileHandle * _Nullable)continuation reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply;
- (void)prepareWASIChildV1:(NSUUID *)request image:(NSString *)image argv:(NSArray<NSString *> *)argv cwd:(NSFileHandle *)cwd env:(NSArray<NSString *> *)env handles:(NSArray<NSFileHandle *> *)handles slots:(NSData *)slots executable:(NSFileHandle *)executable setup:(NSData *)setup reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply;
- (void)prepareNativeChildV1:(NSUUID *)request image:(NSString *)image argv:(NSArray<NSString *> *)argv cwd:(NSFileHandle *)cwd env:(NSArray<NSString *> *)env handles:(NSArray<NSFileHandle *> *)handles slots:(NSData *)slots setup:(NSData *)setup reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply;
- (void)commitChildV1:(NSUUID *)request reply:(void (^)(int))reply;
// Only the worker connection associated with the parked pane may claim.
- (void)claimPaneCommitV1:(NSUUID *)request reply:(void (^)(int))reply;
// A zero error identifies a prepared or committed request. Only a committed
// request returns a logical PID; preparation and failure return 0 for PID.
- (void)childAdmissionV1:(NSUUID *)request reply:(void (^)(int, int, pid_t))reply;
// Nonblocking consume of a logical child: 1 with POSIX status, 0 running, or -errno.
- (void)reapPidV1:(pid_t)pid reply:(void (^)(int, int))reply;
- (void)reapPidUsageV1:(pid_t)pid reply:(void (^)(int, int, NSData *))reply;
- (void)processControlV1:(int)operation target:(pid_t)target value:(int)value reply:(void (^)(int))reply;
- (void)commandTerminalV1:(NSFileHandle *)input attach:(BOOL)attach reply:(void (^)(int))reply;
- (void)streamTerminalV1:(NSFileHandle *)file operation:(int)operation value:(int)value input:(NSData *)input reply:(void (^)(int, NSData *))reply;
// Fixed device, not a path lookup. Only O_RDONLY, O_WRONLY and O_RDWR are accepted.
- (void)openNullDeviceV1:(int)access reply:(void (^)(int, NSFileHandle * _Nullable))reply;
// Open one regular file within a directory already delegated to this lease.
- (void)openReadOnlyFileV1:(NSFileHandle *)directory path:(NSString *)path follow:(BOOL)follow reply:(void (^)(int, NSFileHandle * _Nullable))reply;
- (void)terminal:(NSData * _Nonnull)request reply:(void (^ _Nonnull)(NSInteger, NSData * _Nonnull, NSString * _Nonnull))reply;
- (void)spawnChild:(NSString *)command cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate reply:(void (^)(int, NSString *, NSFileHandle *, NSFileHandle *))reply;
- (void)pollChild:(NSString *)token reply:(void (^)(int, int))reply;
- (void)closeChildInput:(NSString *)token reply:(void (^)(int))reply;
- (void)cancelChild:(NSString *)token reply:(void (^)(int))reply;
- (void)spawnHostChild:(NSString *)command cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate reply:(void (^)(int, NSString *, NSFileHandle *, NSFileHandle *))reply;
- (void)pollChildUsage:(NSString *)token reply:(void (^)(int, int, NSData *))reply;
- (void)resizeChild:(NSString *)token cols:(unsigned)cols rows:(unsigned)rows reply:(void (^)(int))reply;
- (void)interruptChild:(NSString *)token reply:(void (^)(int))reply;
- (void)releaseChild:(NSString *)token;
@end

static inline NSXPCInterface * _Nonnull herdr_pane_wire_interface(void) {
    NSXPCInterface *interface = [NSXPCInterface interfaceWithProtocol:@protocol(HerdrPaneWire)];
    [interface setClasses:[NSSet setWithObjects:NSArray.class, NSFileHandle.class, nil]
               forSelector:@selector(prepareRegisteredPaneV2:image:pid:argv:cwd:directory:env:handles:slots:executable:continuation:reply:)
             argumentIndex:7 ofReply:NO];
    [interface setClasses:[NSSet setWithObjects:NSArray.class, NSFileHandle.class, nil]
               forSelector:@selector(prepareNativePaneV1:image:pid:argv:cwd:directory:env:handles:slots:setup:reply:)
             argumentIndex:7 ofReply:NO];
    return interface;
}

static inline NSXPCInterface * _Nonnull herdr_spawn_broker_wire_interface(void) {
    NSXPCInterface *interface = [NSXPCInterface interfaceWithProtocol:@protocol(HerdrSpawnBrokerWire)];
    [interface setClasses:[NSSet setWithObjects:NSArray.class, NSFileHandle.class, nil]
               forSelector:@selector(prepareRegisteredChildV2:image:argv:cwd:env:handles:slots:executable:continuation:reply:)
             argumentIndex:5 ofReply:NO];
    [interface setClasses:[NSSet setWithObjects:NSArray.class, NSFileHandle.class, nil]
               forSelector:@selector(prepareWASIChildV1:image:argv:cwd:env:handles:slots:executable:setup:reply:)
             argumentIndex:5 ofReply:NO];
    [interface setClasses:[NSSet setWithObjects:NSArray.class, NSFileHandle.class, nil]
               forSelector:@selector(prepareNativeChildV1:image:argv:cwd:env:handles:slots:setup:reply:)
             argumentIndex:5 ofReply:NO];
    return interface;
}

NSObject<HerdrSpawnBrokerWire> * _Nonnull herdr_spawn_broker(void (^ _Nonnull terminal)(NSData * _Nonnull, void (^ _Nonnull)(NSInteger, NSData * _Nonnull, NSString * _Nonnull)));
