// SPDX-License-Identifier: 0BSD
#import "RegisteredChild.h"
#import "ios_system.h"
#include <assert.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <signal.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>

// Foundation supplies both XPC connections. Only process allocation and
// retirement (ExtensionFoundation in the app) are substituted on macOS.
static NSXPCListenerEndpoint *workerEndpoint;
static NSXPCListenerEndpoint *leasedEndpoint;
static NSXPCConnection *workerConnection;
static NSString *indexedWorkerService;
static atomic_uint workerDisconnects;
static atomic_uint workerObservations;
static void (^executorExit)(int);
extern int herdr_host_process_control(void *scope, int operation, pid_t target, int value);
static void (^unused_terminal)(NSData *, void (^)(NSInteger, NSData *, NSString *)) = ^(NSData *request, void (^reply)(NSInteger, NSData *, NSString *)) { abort(); };
void herdr_extension_connect(void (^reply)(NSXPCConnection *, NSError *)) {
#if TARGET_OS_OSX
    if (indexedWorkerService) {
        workerConnection = [[NSXPCConnection alloc] initWithMachServiceName:indexedWorkerService options:0];
    } else
#endif
    {
        workerConnection = [[NSXPCConnection alloc] initWithListenerEndpoint:workerEndpoint];
    }
    workerConnection.exportedInterface = herdr_spawn_broker_wire_interface();
    workerConnection.exportedObject = herdr_spawn_broker(unused_terminal);
    reply(workerConnection, nil);
}
int herdr_extension_observe(NSXPCConnection *connection, pid_t pid, void (^onExit)(int)) {
    atomic_fetch_add(&workerObservations, 1);
    int physicalPID = 0;
    if (pid_for_task(mach_task_self(), &physicalPID) != KERN_SUCCESS || !connection ||
        pid != connection.processIdentifier || (indexedWorkerService ? pid == physicalPID : pid != physicalPID)) return ESRCH;
    executorExit = onExit;
    return 0;
}
void herdr_extension_disconnect(NSXPCConnection *connection) {
    atomic_fetch_add(&workerDisconnects, 1);
    [connection invalidate];
}

@interface EndpointDelegate : NSObject <NSXPCListenerDelegate>
@property(nonatomic, strong) id service;
@property(nonatomic) Protocol *wire;
@end
@implementation EndpointDelegate
- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)connection {
    (void)listener;
    connection.exportedInterface = self.wire == @protocol(HerdrPaneWire) ? herdr_pane_wire_interface() : herdr_spawn_broker_wire_interface();
    connection.exportedObject = self.service;
    [connection resume];
    return YES;
}
@end

static NSXPCListener *listen_xpc(EndpointDelegate *delegate, id service, Protocol *wire) {
    delegate.service = service;
    delegate.wire = wire;
    NSXPCListener *listener = NSXPCListener.anonymousListener;
    listener.delegate = delegate;
    [listener resume];
    return listener;
}

static NSXPCConnection *connect_endpoint(NSXPCListenerEndpoint *endpoint) {
    NSXPCConnection *connection = [[NSXPCConnection alloc] initWithListenerEndpoint:endpoint];
    connection.remoteObjectInterface = herdr_spawn_broker_wire_interface();
    [connection resume];
    return connection;
}
static NSXPCConnection *connect_broker(NSXPCListener *listener) { return connect_endpoint(listener.endpoint); }

#ifdef BROKER_GUEST_PRODUCER
// The hosted producer does not occupy an ExtensionKit slot. Supply only the
// missing first-hop attachment; use the real client and both XPC hops below.
static id<HerdrSpawnBrokerWire> producerBroker;
__attribute__((used, visibility("default")))
int herdr_worker_prepare_registered_child(const char *image, const char *const *argv, int cwd, int executable,
    const char *const *envp, const herdr_process_descriptor *descriptors, size_t count,
    const void *metadata, size_t size, void **out) {
    int error;
    HerdrRegisteredChild *job = herdr_prepare_registered_child(^id<HerdrSpawnBrokerWire> { return producerBroker; },
        image, argv, cwd, executable, envp, descriptors, count, metadata, size, nil, &error);
    *out = job ? (__bridge_retained void *)job : NULL;
    return error;
}
#endif

static atomic_int writer = -1;
static const char preopenLabel[] = "guest/\xc3\xa9 'cap'";

static void check_preopen(int directory) {
    int witness = openat(directory, "cap-witness", O_RDONLY | O_CLOEXEC);
    char seen = 0;
    assert(witness >= 0 && read(witness, &seen, 1) == 1 && seen == 'R');
    assert(close(witness) == 0);
}
extern int ios_execve(const char *, char *const [], char *[]);
extern void ios_exit(int) __dead2;
extern pid_t ios_reserveWorkerPid(void);
extern void ios_storeWorkerThread(pid_t, pthread_t);
extern void ios_dropWorkerPid(pid_t);

__attribute__((used, visibility("default"))) int broker_replacement_fixture(int argc, char **argv) {
    assert(argc == 4 && !strcmp(argv[0], "replacement 'argv zero'") && !argv[1][0] && !strcmp(argv[2], "quoted ; $HOME"));
    char *end;
    long before = strtol(argv[3], &end, 10);
    assert(!*end && before > 0 && herdr_worker_logical_pid() == before);
    const char *env = ios_getenv("TYPED_REPLACEMENT");
    assert(env && !strcmp(env, "exact 'env'") && !ios_getenv("TYPED_ARGUMENT"));
    herdr_process_descriptor descriptors[4];
    size_t count;
    bool live = ios_getenv("TYPED_LIVE_DESCRIPTORS") != NULL;
    const char *preopens = ios_getenv("TYPED_PREOPEN_REPLACEMENT");
    bool exactFDs = ios_getenv("TYPED_EXACT_REPLACEMENT") != NULL;
    if (exactFDs) {
        const herdr_process_directory_slot exact = {-1, HERDR_PROCESS_EXACT_FDS};
        void *metadata = NULL;
        size_t size = 0;
        assert(herdr_worker_take_process_capabilities(descriptors, 4, &count, &metadata, &size) == 0 && count == 1);
        assert(metadata && size == sizeof(exact) && !memcmp(metadata, &exact, size));
        free(metadata);
        assert(descriptors[0].slot == 1 && descriptors[0].flags == HERDR_PROCESS_WRITE);
        assert(lseek(descriptors[0].fd, 0, SEEK_CUR) == 2);
        assert(write(descriptors[0].fd, "Y", 1) == 1 && close(descriptors[0].fd) == 0);
        assert(herdr_worker_take_process_capabilities(descriptors, 4, &count, &metadata, &size) == EALREADY);
        assert(count == 0 && !metadata && size == 0);
    } else if (preopens) {
        bool empty = !strcmp(preopens, "empty");
        void *metadata = NULL;
        size_t size = 0;
        assert(herdr_worker_take_process_descriptors(descriptors, 4, &count) == ENOTSUP);
        assert(herdr_worker_take_process_capabilities(descriptors, 4, &count, &metadata, &size) == 0 && count == (empty ? 1 : 2));
        if (empty) {
            const herdr_process_directory_slot exact = {-1, -1};
            assert(metadata && size == sizeof(exact) && !memcmp(metadata, &exact, sizeof(exact)));
        } else {
            const herdr_process_directory_slot expected = {52, sizeof(preopenLabel)};
            assert(descriptors[1].slot == 52 && !descriptors[1].flags && metadata && size == sizeof(expected) + sizeof(preopenLabel));
            assert(!memcmp(metadata, &expected, sizeof(expected)));
            assert(!memcmp((char *)metadata + sizeof(expected), preopenLabel, sizeof(preopenLabel)));
            check_preopen(descriptors[1].fd);
            assert(close(descriptors[1].fd) == 0);
        }
        free(metadata);
    } else {
        assert(herdr_worker_take_process_descriptors(descriptors, 4, &count) == 0 && count == 1);
    }
    if (!exactFDs) {
        assert(descriptors[0].slot == (live ? 60 : 50) && !descriptors[0].flags);
        char byte;
        assert(read(descriptors[0].fd, &byte, 1) == 1 && byte == (live ? 'C' : 'B') && close(descriptors[0].fd) == 0);
    }
    int marker = open("worker-entered", O_WRONLY | O_CREAT | O_EXCL, 0600);
    size_t length = strlen(argv[3]);
    assert(marker >= 0 && write(marker, argv[3], length) == (ssize_t)length && close(marker) == 0);
    return write(fileno(thread_stdout), "R", 1) == 1 ? 127 : 93;
}

__attribute__((used, visibility("default"))) int broker_admission_fixture(int argc, char **argv) {
    if (argc == 4 && !ios_getenv("TYPED_NAMED_FILE")) {
        pid_t pid = herdr_worker_logical_pid();
        assert(pid > 0);
        char originalPID[32];
        snprintf(originalPID, sizeof(originalPID), "%d", pid);
        char *args[] = {"replacement 'argv zero'", "", "quoted ; $HOME", originalPID, NULL};
        char *env[] = {"TYPED_REPLACEMENT=exact 'env'", "TYPED_LIVE_DESCRIPTORS=1", NULL};
        if (!strcmp(argv[3], "reexec-exact-fds")) {
            env[1] = "TYPED_EXACT_REPLACEMENT=1";
            herdr_process_descriptor snapshot[3];
            const herdr_process_directory_slot exact = {-1, HERDR_PROCESS_EXACT_FDS};
            size_t count = 0, size = 0;
            void *metadata = NULL;
            assert(herdr_worker_take_process_capabilities(snapshot, 3, &count, &metadata, &size) == 0 && count == 2);
            assert(metadata && size == sizeof(exact) && !memcmp(metadata, &exact, size));
            assert(snapshot[0].slot == 1 && snapshot[0].flags == HERDR_PROCESS_WRITE);
            assert(snapshot[1].slot == 50 && snapshot[1].flags == (FD_CLOEXEC | HERDR_PROCESS_READ));
            assert(herdr_worker_prepare_exec_with_capabilities("broker-replacement-fixture", args, env, snapshot, count, NULL, 0) == EINVAL);
            const herdr_process_directory_slot onlyPreopens = {-1, HERDR_PROCESS_EXACT_PREOPENS};
            assert(herdr_worker_prepare_exec_with_capabilities("broker-replacement-fixture", args, env, snapshot + 1, 1,
                                                               &onlyPreopens, sizeof(onlyPreopens)) == EINVAL);
            assert(herdr_worker_prepare_exec_with_capabilities("missing-replacement", args, env, snapshot, count, metadata, size) == ENOENT);
            assert(write(snapshot[0].fd, "X", 1) == 1 && lseek(snapshot[1].fd, 0, SEEK_CUR) == 2);
            assert(write(fileno(thread_stdout), "E", 1) == 1);
            assert(pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, NULL) == 0);
            assert(herdr_worker_prepare_exec_with_capabilities("broker-replacement-fixture", args, env, snapshot, count, metadata, size) == 0);
            for (size_t i = 0; i < count; i++) assert(close(snapshot[i].fd) == 0);
            free(metadata);
            ios_exit(0);
        }
        if (!strcmp(argv[3], "reexec-preopen") || !strcmp(argv[3], "reexec-preopen-empty")) {
            bool empty = !strcmp(argv[3], "reexec-preopen-empty");
            env[1] = empty ? "TYPED_PREOPEN_REPLACEMENT=empty" : "TYPED_PREOPEN_REPLACEMENT=1";
            herdr_process_descriptor snapshot[4];
            size_t count = 0, size = 0;
            void *metadata = NULL;
            assert(herdr_worker_take_process_capabilities(snapshot, 4, &count, &metadata, &size) == 0 && count == 4);
            assert(snapshot[2].slot == 52 && snapshot[2].flags == (empty ? FD_CLOEXEC : 0));
            assert(snapshot[3].slot == 53 && snapshot[3].flags == FD_CLOEXEC);
            assert(herdr_worker_prepare_exec_with_capabilities("broker-replacement-fixture", args, env, snapshot, count, NULL, 0) == EINVAL);
            assert(herdr_worker_prepare_exec_with_capabilities("broker-replacement-fixture", args, env, snapshot, count, metadata, size - 1) == EINVAL);
            assert(herdr_worker_prepare_exec_with_capabilities("missing-replacement", args, env, snapshot, count, metadata, size) == ENOENT);
            check_preopen(snapshot[2].fd);
            check_preopen(snapshot[3].fd);
            assert(write(fileno(thread_stdout), "E", 1) == 1);
            assert(pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, NULL) == 0);
            assert(herdr_worker_prepare_exec_with_capabilities("broker-replacement-fixture", args, env, snapshot, count, metadata, size) == 0);
            for (size_t i = 0; i < count; i++) assert(close(snapshot[i].fd) == 0);
            free(metadata);
            ios_exit(0);
        }
        if (!strcmp(argv[3], "reexec-live")) {
            herdr_process_descriptor snapshot[2];
            size_t count;
            assert(herdr_worker_take_process_descriptors(snapshot, 2, &count) == 0 && count == 2);
            snapshot[0].slot = 60;
            snapshot[1].slot = 60;
            assert(herdr_worker_prepare_exec_with_descriptors("broker-replacement-fixture", args, env, snapshot, count) == EINVAL);
            snapshot[1].slot = 61;
            assert(herdr_worker_prepare_exec_with_descriptors("missing-replacement", args, env, snapshot, count) == ENOENT);
            char byte;
            assert(read(snapshot[0].fd, &byte, 1) == 1 && byte == 'B' && lseek(snapshot[1].fd, 0, SEEK_CUR) == 2);
            assert(write(fileno(thread_stdout), "E", 1) == 1);
            assert(pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, NULL) == 0);
            assert(herdr_worker_prepare_exec_with_descriptors("broker-replacement-fixture", args, env, snapshot, count) == 0);
            assert(close(snapshot[0].fd) == 0 && close(snapshot[1].fd) == 0);
            ios_exit(0);
        }
        env[1] = NULL;
        char *malformed[] = {"not an assignment", NULL};
        assert(ios_execve("missing-replacement", args, env) == -1 && errno == ENOENT);
        assert(ios_execve("broker-replacement-fixture", args, malformed) == -1 && errno == EINVAL);
        pid_t occupied[128];
        size_t used = 0;
        pid_t occupiedPID;
        while ((occupiedPID = ios_reserveWorkerPid()) > 0) {
            assert(used < sizeof(occupied) / sizeof(*occupied));
            occupied[used++] = occupiedPID;
        }
        assert(used && errno == EAGAIN);
        assert(ios_execve("broker-replacement-fixture", args, env) == -1 && errno == EAGAIN);
        while (used) {
            pid_t released = occupied[--used];
            ios_storeWorkerThread(released, NULL);
            ios_dropWorkerPid(released);
        }
        assert(herdr_worker_logical_pid() == pid && ios_getenv("TYPED_ARGUMENT") && !ios_getenv("TYPED_REPLACEMENT"));
        assert(write(fileno(thread_stdout), "E", 1) == 1);
        ios_execve("broker-replacement-fixture", args, env);
        return 95; // An admitted exec cannot return to this image.
    }
    if (argc == 3 || (argc == 4 && ios_getenv("TYPED_NAMED_FILE"))) {
        const char *value = ios_getenv("TYPED_ARGUMENT");
        assert(!strcmp(argv[0], "literal 'argv zero'") && !argv[1][0] && !strcmp(argv[2], "quoted ; $HOME"));
        assert(value && !strcmp(value, "value 'with quotes'") && !ios_getenv("ASHELL_IOS_SOCKET_INPUT"));
        int directory = -1;
        assert(herdr_worker_duplicate_process_cwd(&directory) == 0 && directory >= 0);
        assert(fcntl(directory, F_GETFD) == FD_CLOEXEC);
        int witness = openat(directory, "cwd-witness", O_RDONLY | O_CLOEXEC);
        char cwdByte;
        assert(witness >= 0 && read(witness, &cwdByte, 1) == 1 && cwdByte == 'R');
        assert(close(witness) == 0 && close(directory) == 0);
        int executable = -1;
        if (ios_getenv("TYPED_HELD_IMAGE")) {
            const char *const *environment = NULL;
            assert(herdr_worker_take_process_executable(&executable, &environment) == 0);
            assert(environment && !strcmp(environment[0], "TYPED_ARGUMENT=value 'with quotes'") &&
                   !strcmp(environment[1], "TYPED_EXACT_FDS=1") &&
                   !strcmp(environment[2], "TYPED_HELD_IMAGE=1") &&
                   !strcmp(environment[3], "REPEATED=one") && !strcmp(environment[4], "REPEATED=two") && !environment[5]);
            struct stat image;
            char bytes[4];
            assert(fstat(executable, &image) == 0 && image.st_nlink == 0);
            assert(fcntl(executable, F_GETFD) == FD_CLOEXEC);
            assert(pread(executable, bytes, sizeof(bytes), 0) == sizeof(bytes) && !memcmp(bytes, "\0asm", sizeof(bytes)));
            assert(lseek(executable, 0, SEEK_CUR) == 3 && close(executable) == 0);
        }
        assert(herdr_worker_take_process_executable(&executable, NULL) == ENOENT && executable == -1);
        herdr_process_descriptor inherited[3];
        size_t count = 0;
        if (ios_getenv("TYPED_EXACT_FDS")) {
            void *metadata = NULL;
            size_t size = 0;
            const herdr_process_directory_slot exact = {-1, -2};
            assert(herdr_worker_take_process_capabilities(inherited, 2, &count, &metadata, &size) == 0);
            assert(count == 2 && size == sizeof(exact) && !memcmp(metadata, &exact, size));
            free(metadata);
            assert(inherited[0].slot == 1 && inherited[0].flags == HERDR_PROCESS_WRITE);
            assert(inherited[1].slot == 50 && inherited[1].flags == (FD_CLOEXEC | HERDR_PROCESS_READ));
            char byte;
            assert(write(inherited[0].fd, "W", 1) == 1 && close(inherited[0].fd) == 0);
            assert(read(inherited[1].fd, &byte, 1) == 1 && close(inherited[1].fd) == 0 && byte == 'C');
            int fd = open("worker-entered", O_WRONLY | O_CREAT | O_EXCL, 0600);
            return fd >= 0 && write(fd, "B", 1) == 1 && close(fd) == 0 ? 127 : 92;
        }
        if (ios_getenv("TYPED_PREOPEN")) {
            assert(herdr_worker_take_process_descriptors(inherited, 3, &count) == ENOTSUP);
            void *metadata = NULL;
            size_t size = 0;
            assert(herdr_worker_take_process_capabilities(inherited, 2, &count, &metadata, &size) == ERANGE);
            assert(count == 3 && !metadata && size == 0);
            assert(herdr_worker_take_process_capabilities(inherited, 3, &count, &metadata, &size) == 0);
            const herdr_process_directory_slot expected = {52, sizeof(preopenLabel)};
            assert(count == 3 && inherited[2].slot == 52 && inherited[2].flags == FD_CLOEXEC);
            assert(size == sizeof(expected) + sizeof(preopenLabel) && metadata);
            assert(!memcmp(metadata, &expected, sizeof(expected)));
            assert(!memcmp((char *)metadata + sizeof(expected), preopenLabel, sizeof(preopenLabel)));
            free(metadata);
            check_preopen(inherited[2].fd);
            if (ios_getenv("TYPED_NAMED_FILE")) {
                int opened = -1;
                char witness = 0;
                assert(herdr_worker_open_readonly_file(inherited[2].fd, "alias", true, &opened) == 0);
                assert(fcntl(opened, F_GETFD) == FD_CLOEXEC && (fcntl(opened, F_GETFL) & O_ACCMODE) == O_RDONLY);
                assert(read(opened, &witness, 1) == 1 && witness == 'R' && close(opened) == 0);
                assert(herdr_worker_open_readonly_file(inherited[2].fd, "escape", true, &opened) == EPERM && opened == -1);
                int root = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
                assert(root >= 0 && argv[3][0] == '/');
                assert(herdr_worker_open_readonly_file(root, argv[3] + 1, true, &opened) == 0);
                assert(read(opened, &witness, 1) == 1 && witness == 'N' && close(opened) == 0);
                char *unlisted;
                assert(asprintf(&unlisted, "%s-unlisted", argv[3] + 1) >= 0);
                assert(herdr_worker_open_readonly_file(root, unlisted, true, &opened) == EPERM && opened == -1);
                free(unlisted);
                assert(close(root) == 0);
            }
            assert(close(inherited[2].fd) == 0);
            char *args[] = {argv[0], NULL};
            assert(herdr_worker_prepare_exec_with_descriptors("broker-replacement-fixture", args, NULL, inherited, 2) == ENOTSUP);
        } else {
            assert(herdr_worker_take_process_descriptors(inherited, 1, &count) == ERANGE && count == 2);
            assert(herdr_worker_take_process_descriptors(inherited, 2, &count) == 0 && count == 2);
        }
        assert(inherited[0].slot == 50 && inherited[0].flags == 0);
        assert(inherited[1].slot == 51 && inherited[1].flags == FD_CLOEXEC);
        char bytes[2];
        struct stat file;
        assert(fstat(inherited[0].fd, &file) == 0 && file.st_nlink == 0);
        assert(fcntl(inherited[0].fd, F_GETFD) == FD_CLOEXEC && (fcntl(inherited[1].fd, F_GETFL) & O_NONBLOCK));
        assert(read(inherited[0].fd, bytes, 1) == 1 && close(inherited[0].fd) == 0);
        assert(read(inherited[1].fd, bytes + 1, 1) == 1 && close(inherited[1].fd) == 0 && !memcmp(bytes, "BC", 2));
        if (ios_getenv("TYPED_PREOPEN")) {
            void *metadata = NULL;
            size_t metadataSize = 0;
            assert(herdr_worker_take_process_capabilities(inherited, 2, &count, &metadata, &metadataSize) == 0 && count == 0);
            assert(!metadata && metadataSize == 0);
        } else {
            assert(herdr_worker_take_process_descriptors(inherited, 2, &count) == 0 && count == 0);
        }
        char *args[] = {argv[0], NULL};
        assert(ios_execve("broker-replacement-fixture", args, NULL) == -1 && errno == ENOTSUP);
        int fd = open("worker-entered", O_WRONLY | O_CREAT | O_EXCL, 0600);
        return fd >= 0 && write(fd, "B", 1) == 1 && close(fd) == 0 ? 127 : 92;
    }
    int inherited = dup(fileno(thread_stdout));
    if (inherited < 0) return 90;
    atomic_store(&writer, inherited);
    int fd = open("worker-entered", O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd < 0 || write(fd, "B", 1) != 1 || close(fd)) return 90;
    if (ios_getenv("HERDR_FIXTURE_HOLD_EXIT")) {
        char byte;
        if (read(fileno(thread_stdin), &byte, 1) != 1) return 91;
    }
    return 3;
}

static id<HerdrSpawnBrokerWire> broker_proxy(NSXPCConnection *connection) {
    return [connection synchronousRemoteObjectProxyWithErrorHandler:^(NSError *failure) {
        fprintf(stderr, "broker transport: %s\n", failure.localizedDescription.UTF8String);
        _Exit(89);
    }];
}

// Inject transport failure after forwarding the commit to the real worker.
@interface DropCommitReply : NSObject
@property(nonatomic, strong) NSObject<HerdrPaneWire> *worker;
@property(nonatomic, copy) NSString *marker;
@property(nonatomic) BOOL beforeClaim;
@property(nonatomic) BOOL dropReply;
@property(nonatomic) BOOL invalidCompletion;
@property(nonatomic) BOOL wrongPeerPID;
@property(atomic, strong) NSFileHandle *substituteDirectory;
@property(atomic, strong) NSData *substituteSlots;
@property(nonatomic) BOOL simulateExecutorDeath;
@property(nonatomic) BOOL deathAfterSignal;
@property(nonatomic) BOOL resetCompletion;
@property(nonatomic) int executorStatus;
@end
@implementation DropCommitReply
- (id)forwardingTargetForSelector:(SEL)selector {
    return [self.worker respondsToSelector:selector] ? self.worker : [super forwardingTargetForSelector:selector];
}
- (void)preparePaneV1:(NSUUID *)request command:(NSString *)command cwd:(NSData *)cwd home:(NSData *)home documents:(NSData *)documents probe:(NSString *)probe env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply {
    [self.worker preparePaneV1:request command:command cwd:cwd home:home documents:documents probe:probe env:env cols:cols rows:rows tty:tty separateStderr:separate reply:^(int result, NSFileHandle *output, NSFileHandle *errors, int pid) {
        reply(result, output, errors, self.wrongPeerPID ? pid + 1 : pid);
    }];
}
- (void)prepareRegisteredPaneV2:(NSUUID *)request image:(NSString *)image pid:(pid_t)pid argv:(NSArray<NSString *> *)argv cwd:(NSData *)cwd directory:(NSFileHandle *)directory env:(NSArray<NSString *> *)env handles:(NSArray<NSFileHandle *> *)handles slots:(NSData *)slots executable:(NSFileHandle *)executable continuation:(NSFileHandle *)continuation reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply {
    [self.worker prepareRegisteredPaneV2:request image:image pid:pid argv:argv cwd:cwd directory:self.substituteDirectory ?: directory
                                   env:env handles:handles slots:self.substituteSlots ?: slots executable:executable continuation:continuation reply:reply];
}
- (void)bindBrokerEndpointV2:(NSUUID *)request endpoint:(NSXPCListenerEndpoint *)endpoint mask:(int)mask priority:(NSNumber *)priority ignoreHup:(BOOL)ignoreHup reply:(void (^)(int))reply {
    [self.worker bindBrokerEndpointV2:request endpoint:endpoint mask:mask priority:priority ignoreHup:ignoreHup reply:^(int error) {
        if (!error) leasedEndpoint = endpoint;
        reply(error);
    }];
}
- (void)terminate:(void (^)(void))reply {
    // Termination is the ExtensionFoundation boundary here: the service and
    // fixture share a process. releasePane still runs on the real service.
    reply();
}
- (void)signalPaneV1:(NSUUID *)request signal:(int)signal reply:(void (^)(int))reply {
    if (self.deathAfterSignal) {
        // The fixture and worker share a Darwin process. Acknowledge delivery
        // at the worker boundary; the test separately supplies kernel death.
        assert(signal == SIGTERM || signal == 0);
        reply(0);
    } else [self.worker signalPaneV1:request signal:signal reply:reply];
}
- (void)commitTrackedPaneV1:(NSUUID *)request completion:(NSFileHandle *)writer reply:(void (^)(int))reply {
    NSXPCConnection *connection = NSXPCConnection.currentConnection;
    assert(connection);
    if (self.beforeClaim) { [connection invalidate]; return; }
    if (self.invalidCompletion) {
        int fd = open("/dev/null", O_RDWR | O_CLOEXEC);
        assert(fd >= 0);
        NSFileHandle *device = [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
        [self.worker commitTrackedPaneV1:request completion:device reply:reply];
        return;
    }
    if (!self.dropReply && !self.simulateExecutorDeath) {
        [self.worker commitTrackedPaneV1:request completion:writer reply:reply];
        return;
    }
    NSFileHandle *completion = writer;
    NSFileHandle *discardedReader = nil;
    if (self.resetCompletion) {
        int pair[2];
        assert(socketpair(AF_UNIX, SOCK_DGRAM, 0, pair) == 0);
        completion = [[NSFileHandle alloc] initWithFileDescriptor:pair[1] closeOnDealloc:YES];
        discardedReader = [[NSFileHandle alloc] initWithFileDescriptor:pair[0] closeOnDealloc:YES];
    }
    [self.worker commitTrackedPaneV1:request completion:completion reply:^(int error) {
        if (discardedReader) {
            // Drop the real receipt peer, as when a worker dies before it sends.
            [writer closeFile];
            [discardedReader closeFile];
        }
        if (error) { reply(error); return; }
        // O_CREAT publishes the path before the write. Cut only after the
        // effect, not in the window where a newly created file is empty.
        NSData *expected = [NSData dataWithBytes:"B" length:1];
        for (unsigned i = 0; i < 100 && ![[NSData dataWithContentsOfFile:self.marker] isEqualToData:expected]; i++) usleep(10000);
        assert([[NSData dataWithContentsOfFile:self.marker] isEqualToData:expected]);
        if (self.deathAfterSignal) { reply(0); return; }
        if (self.simulateExecutorDeath) {
            // The co-process fixture cannot kill just the worker. The real
            // kqueue source is tested independently by worker-observer.swift.
            assert(executorExit);
            executorExit(self.executorStatus);
            [connection invalidate];
            return;
        }
        // Observe only from within the worker. No host poll has fetched exit.
        __block int done = 0;
        for (unsigned i = 0; i < 100 && !done; i++) {
            [self.worker poll:^(int result, int status) {
                assert(result >= 0);
                done = result;
                if (done) assert(status == 3);
            }];
            if (!done) usleep(10000);
        }
        assert(done == 1);
        [connection invalidate];
    }];
}
@end

// Lose the first-hop reply only after the real broker has committed.
@interface DropBrokerCommitReply : NSObject
@property(nonatomic, strong) NSObject<HerdrSpawnBrokerWire> *broker;
@property(atomic) BOOL dropped;
@end
@implementation DropBrokerCommitReply
- (id)forwardingTargetForSelector:(SEL)selector {
    return [self.broker respondsToSelector:selector] ? self.broker : [super forwardingTargetForSelector:selector];
}
- (void)commitChildV1:(NSUUID *)request reply:(void (^)(int))reply {
    NSXPCConnection *incoming = NSXPCConnection.currentConnection;
    [self.broker commitChildV1:request reply:^(int code) {
        if (code || self.dropped) { reply(code); return; }
        self.dropped = YES;
        [incoming invalidate];
    }];
}
@end

#ifdef BROKER_WEBVIEW_PRODUCER
extern int fixture_webview_producer(const char *cwd, const char *parent, const char *url, FILE *output, FILE *errors);
#endif

static void deadline(int signal) { (void)signal; _Exit(124); }
int main(int argc, char **argv) {
    @autoreleasepool {
#if TARGET_OS_OSX
        if (argc == 2 && !strcmp(argv[1], "--indexed-worker")) {
            const char *name = getenv("BROKER_INDEXED_SERVICE");
            assert(name);
            joinMainThread = false;
            EndpointDelegate *delegate __attribute__((objc_precise_lifetime)) = [EndpointDelegate new];
            delegate.service = herdr_worker_service();
            delegate.wire = @protocol(HerdrPaneWire);
            NSXPCListener *listener __attribute__((objc_precise_lifetime)) = [[NSXPCListener alloc] initWithMachServiceName:@(name)];
            listener.delegate = delegate;
            [listener resume];
            dispatch_main();
        }
#endif
        bool legacy = argc == 3 && strcmp(argv[2], "legacy") == 0;
        bool dropWorkerReply = argc == 3 && strcmp(argv[2], "drop-worker-reply") == 0;
        bool dropBeforeClaim = argc == 3 && strcmp(argv[2], "drop-before-claim") == 0;
        bool invalidCompletion = argc == 3 && strcmp(argv[2], "invalid-completion") == 0;
        bool wrongPeerPID = argc == 3 && strcmp(argv[2], "wrong-peer-pid") == 0;
        bool observedAfterSignal = argc == 3 && !strcmp(argv[2], "observed-death-after-signal");
        bool resetCompletion = argc == 3 && !strcmp(argv[2], "death-reset-completion");
        bool deathAfterSignal = resetCompletion || observedAfterSignal || (argc == 3 && !strcmp(argv[2], "death-after-signal"));
        bool missingDeathStatus = (deathAfterSignal && !observedAfterSignal) || (argc == 3 && !strcmp(argv[2], "death-unobserved-status"));
        bool simulateExecutorDeath = deathAfterSignal || missingDeathStatus || (argc == 3 && !strcmp(argv[2], "executor-death"));
        bool reconnectLease = argc == 3 && strcmp(argv[2], "reconnect-lease") == 0;
        bool reexecLive = argc == 3 && strcmp(argv[2], "typed-exec-live-fds") == 0;
        bool preopenExecEmpty = argc == 3 && strcmp(argv[2], "typed-exec-preopen-empty") == 0;
        bool preopenExec = preopenExecEmpty || (argc == 3 && strcmp(argv[2], "typed-exec-preopen") == 0);
        bool exactExec = argc == 3 && strcmp(argv[2], "typed-exec-exact-fds") == 0;
        bool reexec = preopenExec || reexecLive || exactExec || (argc == 3 && strcmp(argv[2], "typed-exec") == 0);
        bool namedFile = argc == 3 && !strcmp(argv[2], "typed-named-file");
        bool preopen = namedFile || preopenExec || (argc == 3 && strcmp(argv[2], "typed-preopen") == 0);
        bool dropClientCommit = argc == 3 && strcmp(argv[2], "typed-client-reconnect") == 0;
        bool guestProducer = argc == 3 && strcmp(argv[2], "typed-guest-wasmkit") == 0;
#ifdef BROKER_WEBVIEW_PRODUCER
        bool webviewProducer = argc == 3 && strcmp(argv[2], "typed-guest-webview") == 0;
#else
        bool webviewProducer = false;
#endif
        bool indexedJSC = argc == 3 && strcmp(argv[2], "indexed-jsc-restore") == 0;
        bool indexedRestore = indexedJSC || (argc == 3 && strcmp(argv[2], "indexed-restore") == 0);
        bool hostRetired = argc == 3 && strcmp(argv[2], "typed-host-retired") == 0;
        bool hostJSC = argc == 3 && strcmp(argv[2], "typed-host-jsc") == 0;
        bool hostClient = hostRetired || hostJSC || (argc == 3 && strcmp(argv[2], "typed-host-wasmkit") == 0);
        bool wasmkitImage = hostClient || (argc == 3 && strcmp(argv[2], "typed-client-wasmkit") == 0);
        bool heldImage = wasmkitImage || (argc == 3 && strcmp(argv[2], "typed-client-image") == 0);
        bool exactFDs = heldImage || dropClientCommit || (argc == 3 && strcmp(argv[2], "typed-exact-fds") == 0);
        bool typed = preopen || reexec || exactFDs || (argc == 3 && strcmp(argv[2], "typed-root") == 0);
        assert(argc == 2 || legacy || dropWorkerReply || dropBeforeClaim || invalidCompletion || wrongPeerPID || simulateExecutorDeath || reconnectLease || typed || guestProducer || webviewProducer || indexedRestore);
        signal(SIGALRM, deadline);
        // WebKit can cold-start a separate WebContent process and load the
        // browser bundle before either broker hop. Keep a bounded watchdog.
        alarm(webviewProducer ? 120 : guestProducer || typed || indexedRestore ? 45 : 12);
        joinMainThread = false;
        if (indexedRestore) {
            // Find the public entry dynamically so a frozen host produces a
            // distinct missing-entry failure instead of an unrelated link error.
            typedef int (*prepare_fork)(void *, const char *const *, int, int, int, const char *const *,
                const herdr_process_descriptor *, size_t, const void *, size_t, void **);
            prepare_fork prepare = (prepare_fork)dlsym(RTLD_DEFAULT,
                indexedJSC ? "herdr_host_prepare_indexed_jsc_fork" : "herdr_host_prepare_indexed_fork");
            if (!prepare) { fputs("indexed fork admission unavailable\n", stderr); return 90; }
            const char *service = getenv("BROKER_INDEXED_SERVICE");
            assert(service);
            indexedWorkerService = @(service);
            int cwd = open(argv[1], O_RDONLY | O_DIRECTORY | O_CLOEXEC);
            int image = openat(cwd, "image.wasm", O_RDWR | O_NOFOLLOW | O_CLOEXEC);
            int snapshot = openat(cwd, "valid.asw", O_RDWR | O_NOFOLLOW | O_CLOEXEC);
            int wrong = open(getenv("BROKER_INDEXED_WRONG_SNAPSHOT"), O_RDONLY | O_CLOEXEC);
            int wrongEngine = open(getenv("BROKER_INDEXED_WRONG_ENGINE"), O_RDONLY | O_CLOEXEC);
            assert(cwd >= 0 && image >= 0 && snapshot >= 0 && wrong >= 0 && wrongEngine >= 0);
            assert(lseek(snapshot, 7, SEEK_SET) == 7 && lseek(image, 3, SEEK_SET) == 3);
            int ends[2];
            assert(pipe(ends) == 0 && fcntl(ends[0], F_SETFL, O_NONBLOCK) == 0);
            int receiver = ends[0], sender = ends[1];
            const herdr_process_descriptor inherited = {sender, 60, FD_CLOEXEC | HERDR_PROCESS_WRITE};
            const herdr_process_directory_slot exact = {-1, HERDR_PROCESS_EXACT_FDS};
            dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            dispatch_async(queue, ^{
                const char *args[] = {"indexed-fork", NULL};
                const char *env[] = {NULL};
                void *scope = herdr_host_registered_scope();
                void *job = NULL;
                assert(scope && prepare(scope, args, cwd, image, wrong, env, NULL, 0, &exact, sizeof(exact), &job) == ENOEXEC);
                assert(!job && atomic_load(&workerObservations) == 0);
                assert(prepare(scope, args, cwd, image, wrongEngine, env, NULL, 0, &exact, sizeof(exact), &job) == ENOEXEC);
                assert(!job && atomic_load(&workerObservations) == 0);
                assert(prepare(scope, args, cwd, image, snapshot, env, &inherited, 1, &exact, sizeof(exact), &job) == 0 && job);
                assert(close(sender) == 0);
                char witness = 0;
                assert(read(receiver, &witness, 1) == -1 && errno == EAGAIN);
                assert(lseek(image, 0, SEEK_CUR) == 3 && lseek(snapshot, 0, SEEK_CUR) == 7);
                // Preparation pins decoded bytes. Truncate both caller-owned
                // fixture copies before commit and still resume the old frame.
                assert(ftruncate(image, 0) == 0 && ftruncate(snapshot, 0) == 0);
                assert(close(image) == 0 && close(snapshot) == 0 && close(wrong) == 0 && close(wrongEngine) == 0 && close(cwd) == 0);
                pid_t pid = 0, same = 0;
                assert(herdr_host_commit_registered_child(job, &pid) == 0 && pid >= 128);
                assert(herdr_host_commit_registered_child(job, &same) == 0 && same == pid);
                int status = -1, ready;
                while ((ready = herdr_host_reap_registered_child(job, &status)) == 0) usleep(10000);
                assert(ready == 1 && status == W_EXITCODE(110, 0));
                assert(read(receiver, &witness, 1) == 1 && witness == 'P');
                assert(herdr_host_reap_registered_child(job, &status) == -ECHILD);
                assert(atomic_load(&workerObservations) == 1);
                herdr_host_release_registered_child(job);
                herdr_host_release_registered_scope(scope);
                assert(read(receiver, &witness, 1) == 0 && close(receiver) == 0);
                dispatch_semaphore_signal(done);
            });
            dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
            puts("process-broker-indexed-restore-ok");
            return 0;
        }
        NSString *home = @(argv[1]);
        NSString *cwd = [home stringByAppendingPathComponent:@"Documents"];
        NSString *marker = [cwd stringByAppendingPathComponent:@"worker-entered"];
        NSObject<HerdrPaneWire> *service = herdr_worker_service();
        id workerService = service;
        DropCommitReply *fault = nil;
        if (dropWorkerReply || dropBeforeClaim || invalidCompletion || wrongPeerPID || simulateExecutorDeath || reconnectLease || typed || guestProducer || webviewProducer) {
            fault = [DropCommitReply new];
            fault.worker = service;
            fault.marker = marker;
            fault.beforeClaim = dropBeforeClaim;
            fault.dropReply = dropWorkerReply;
            fault.invalidCompletion = invalidCompletion;
            fault.wrongPeerPID = wrongPeerPID;
            fault.simulateExecutorDeath = simulateExecutorDeath;
            fault.deathAfterSignal = deathAfterSignal;
            fault.resetCompletion = resetCompletion;
            fault.executorStatus = missingDeathStatus ? -1 : SIGKILL;
            workerService = fault;
        }
        EndpointDelegate *worker __attribute__((objc_precise_lifetime)) = [EndpointDelegate new];
        NSXPCListener *workerListener __attribute__((objc_precise_lifetime)) = listen_xpc(worker, workerService, @protocol(HerdrPaneWire));
        workerEndpoint = workerListener.endpoint;
        EndpointDelegate *owned __attribute__((objc_precise_lifetime)) = [EndpointDelegate new];
        EndpointDelegate *foreign __attribute__((objc_precise_lifetime)) = [EndpointDelegate new];
        NSObject<HerdrSpawnBrokerWire> *broker = herdr_spawn_broker(unused_terminal);
        NSXPCListener *listener = listen_xpc(owned, broker, @protocol(HerdrSpawnBrokerWire));
        EndpointDelegate *clientDelegate __attribute__((objc_precise_lifetime)) = nil;
        NSXPCListener *clientListener __attribute__((objc_precise_lifetime)) = nil;
        if (dropClientCommit) {
            DropBrokerCommitReply *drop = [DropBrokerCommitReply new];
            drop.broker = broker;
            clientDelegate = [EndpointDelegate new];
            clientListener = listen_xpc(clientDelegate, drop, @protocol(HerdrSpawnBrokerWire));
        }
        NSXPCListener *other = listen_xpc(foreign, herdr_spawn_broker(unused_terminal), @protocol(HerdrSpawnBrokerWire));
        NSUUID *request = NSUUID.UUID;
        NSXPCConnection *first = connect_broker(listener);
        id<HerdrSpawnBrokerWire> initial = broker_proxy(first);
        __block int code = -1;
        __block int decision = -1;
        __block pid_t logicalPID = -1;
        __block NSFileHandle *output;
        __block NSFileHandle *errors;
#ifdef BROKER_WEBVIEW_PRODUCER
        if (webviewProducer) {
            NSString *nested = [cwd stringByAppendingPathComponent:@"nested"];
            assert(mkdir(nested.fileSystemRepresentation, 0700) == 0);
            NSString *guest = [nested stringByAppendingPathComponent:@"guest"];
            NSData *module = [NSData dataWithContentsOfFile:@(getenv("BROKER_WASM_WEBVIEW_CHILD") ?: "")];
            assert(module.length && [module writeToFile:guest atomically:NO] && chmod(guest.fileSystemRepresentation, 0700) == 0);
            const char header[] = {0, 'a', 's', 'm', 1, 0, 0, 0};
            NSString *bad = [nested stringByAppendingPathComponent:@"bad"];
            assert([[NSData dataWithBytes:header length:sizeof(header)] writeToFile:bad atomically:NO] && chmod(bad.fileSystemRepresentation, 0700) == 0);
            assert([[NSData dataWithBytes:"R" length:1] writeToFile:[nested stringByAppendingPathComponent:@"cwd-witness"] atomically:NO]);
            assert([[NSData dataWithBytes:"X" length:1] writeToFile:[cwd stringByAppendingPathComponent:@"cwd-witness"] atomically:NO]);
            int browser = fixture_webview_producer(cwd.fileSystemRepresentation, getenv("BROKER_WASM_WEBVIEW_PARENT"),
                getenv("BROKER_WASM_WEBVIEW_URL"), stdout, stderr);
            if (browser) fprintf(stderr, "hosted WebView producer status: %d\n", browser);
            assert(browser == 0);
            assert(atomic_load(&workerObservations) == 1);
            assert([[NSData dataWithContentsOfFile:[nested stringByAppendingPathComponent:@"worker-entered"]]
                isEqualToData:[NSData dataWithBytes:"B" length:1]]);
            assert(![NSFileManager.defaultManager fileExistsAtPath:marker] && fflush(stdout) == 0);
            _Exit(0);
        }
#endif
#ifdef BROKER_GUEST_PRODUCER
        if (guestProducer) {
            NSString *guest = [cwd stringByAppendingPathComponent:@"guest"];
            NSString *bad = [cwd stringByAppendingPathComponent:@"bad"];
            NSData *module = [NSData dataWithContentsOfFile:@(getenv("BROKER_WASM_FIXTURE") ?: "")];
            assert(module.length && [module writeToFile:guest atomically:NO] && chmod(guest.fileSystemRepresentation, 0700) == 0);
            assert([[NSData dataWithBytes:"invalid" length:7] writeToFile:bad atomically:NO] && chmod(bad.fileSystemRepresentation, 0700) == 0);
            NSString *noEntry = [cwd stringByAppendingPathComponent:@"no-entry"];
            const uint8_t emptyWasm[] = {0, 'a', 's', 'm', 1, 0, 0, 0};
            assert([[NSData dataWithBytes:emptyWasm length:sizeof(emptyWasm)] writeToFile:noEntry atomically:NO]);
            assert(chmod(noEntry.fileSystemRepresentation, 0700) == 0);
            NSString *cwdWitness = [cwd stringByAppendingPathComponent:@"cwd-witness"];
            assert([[NSData dataWithBytes:"R" length:1] writeToFile:cwdWitness atomically:NO]);
            assert(chdir(cwd.fileSystemRepresentation) == 0);
            static const char session[] = "broker-wasmkit-producer";
            ios_switchSession(session);
            ios_setStreams(stdin, stdout, stderr);
            thread_stdin = stdin;
            thread_stdout = stdout;
            thread_stderr = stderr;
            producerBroker = initial;
            void *image = dlopen("@rpath/WasmKitCommand.framework/WasmKitCommand", RTLD_NOW | RTLD_GLOBAL);
            assert(image);
            int (*entry)(int, char **) = dlsym(image, "wasmkit");
            const char *parent = getenv("BROKER_WASM_PARENT");
            assert(entry && parent);
            char *args[] = {"wasmkit", (char *)parent, NULL};
            int exitStatus = entry(2, args);
            if (exitStatus) fprintf(stderr, "broker guest producer status: %d\n", exitStatus);
            assert(exitStatus == 0 && atomic_load(&workerObservations) == 1);
            const char *line = "process-broker-typed-guest-wasmkit-ok\n";
            assert(write(STDOUT_FILENO, line, strlen(line)) == (ssize_t)strlen(line));
            _Exit(0);
        }
#endif
        if (legacy) {
            [initial spawnChild:@"broker-admission-fixture" cwd:cwd env:@[[NSString stringWithFormat:@"HOME=%@", home]]
                           cols:80 rows:24 tty:NO separateStderr:YES reply:^(int result, NSString *token, NSFileHandle *stream, NSFileHandle *stderrStream) {
                code = result; assert(token.length && stream && stderrStream);
            }];
            assert(code == 0);
            NSData *expected = [NSData dataWithBytes:"B" length:1];
            for (unsigned i = 0; i < 100 && ![[NSData dataWithContentsOfFile:marker] isEqualToData:expected]; i++) usleep(10000);
            assert([[NSData dataWithContentsOfFile:marker] isEqualToData:expected]);
            const char *line = "process-broker-legacy-ok\n";
            assert(write(STDOUT_FILENO, line, strlen(line)) == (ssize_t)strlen(line));
            _Exit(0);
        }
        NSUUID *refused = NSUUID.UUID;
        if (typed) {
            NSArray<NSString *> *arguments = @[@"literal 'argv zero'", @"", @"quoted ; $HOME"];
            NSString *namedInput = nil;
            NSString *unlistedInput = nil;
            if (namedFile) {
                NSURL *documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
                assert([NSFileManager.defaultManager createDirectoryAtURL:documents withIntermediateDirectories:YES attributes:nil error:NULL]);
                namedInput = [documents.path stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
                unlistedInput = [namedInput stringByAppendingString:@"-unlisted"];
                for (NSString *path in @[namedInput, unlistedInput]) {
                    int input = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL, 0600);
                    assert(input >= 0 && write(input, "N", 1) == 1 && close(input) == 0);
                }
                arguments = [arguments arrayByAddingObject:namedInput];
            }
            if (reexec) arguments = [arguments arrayByAddingObject:preopenExecEmpty ? @"reexec-preopen-empty" :
                preopenExec ? @"reexec-preopen" : reexecLive ? @"reexec-live" : exactExec ? @"reexec-exact-fds" : @"reexec"];
            NSArray<NSString *> *environment = @[@"TYPED_ARGUMENT=value 'with quotes'"];
            char *template = strdup([home stringByAppendingPathComponent:@"inherit.XXXXXXXX"].fileSystemRepresentation);
            assert(template);
            int inherited = mkstemp(template);
            assert(inherited >= 0 && unlink(template) == 0 && write(inherited, "ABCD", 4) == 4);
            free(template);
            assert(lseek(inherited, 1, SEEK_SET) == 1 && fcntl(inherited, F_SETFL, O_NONBLOCK) == 0);
            int alias = dup(inherited);
            assert(alias >= 0);
            NSArray<NSFileHandle *> *handles = @[[[NSFileHandle alloc] initWithFileDescriptor:inherited closeOnDealloc:YES],
                                                [[NSFileHandle alloc] initWithFileDescriptor:alias closeOnDealloc:YES]];
            const herdr_process_slot description[] = {{50, 0}, {51, FD_CLOEXEC}};
            NSData *slots = [NSData dataWithBytes:description length:sizeof(description)];
            int cwdFD = open(cwd.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
            int fileFD = open("/dev/null", O_RDONLY | O_CLOEXEC);
            assert(cwdFD >= 0 && fileFD >= 0);
            NSFileHandle *directory = [[NSFileHandle alloc] initWithFileDescriptor:cwdFD closeOnDealloc:YES];
            NSFileHandle *file = [[NSFileHandle alloc] initWithFileDescriptor:fileFD closeOnDealloc:YES];
            [initial prepareRegisteredChildV2:NSUUID.UUID image:@"broker-admission-fixture" argv:arguments cwd:file env:environment handles:handles slots:slots executable:nil continuation:nil
                                         reply:^(int result, NSFileHandle *stream, NSFileHandle *stderrStream) {
                code = result; assert(!stream && !stderrStream);
            }];
            assert(code == ENOTDIR && atomic_load(&workerObservations) == 0);
            NSString *moved = [home stringByAppendingPathComponent:@"moved"];
            NSString *movedMarker = [moved stringByAppendingPathComponent:@"worker-entered"];
            int originalWitness = openat(cwdFD, "cwd-witness", O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
            assert(originalWitness >= 0 && write(originalWitness, "R", 1) == 1 && close(originalWitness) == 0);
            assert(rename(cwd.fileSystemRepresentation, moved.fileSystemRepresentation) == 0);
            assert(mkdir(cwd.fileSystemRepresentation, 0700) == 0);
            int replacedFD = open(cwd.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
            assert(replacedFD >= 0);
            int decoyWitness = openat(replacedFD, "cwd-witness", O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
            assert(decoyWitness >= 0 && write(decoyWitness, "X", 1) == 1 && close(decoyWitness) == 0);
            fault.substituteDirectory = [[NSFileHandle alloc] initWithFileDescriptor:replacedFD closeOnDealloc:YES];
            [initial prepareRegisteredChildV2:NSUUID.UUID image:@"broker-admission-fixture" argv:arguments cwd:directory env:environment handles:handles slots:slots executable:nil continuation:nil
                                         reply:^(int result, NSFileHandle *stream, NSFileHandle *stderrStream) {
                code = result; assert(!stream && !stderrStream);
            }];
            assert(code == ESTALE && atomic_load(&workerObservations) == 0);
            fault.substituteDirectory = nil;
            [initial prepareRegisteredChildV2:refused image:@"absent-broker-image" argv:arguments cwd:directory env:environment handles:handles slots:slots executable:nil continuation:nil
                                         reply:^(int result, NSFileHandle *stream, NSFileHandle *stderrStream) {
                code = result; assert(!stream && !stderrStream);
            }];
            assert(code == ENOENT && access(marker.fileSystemRepresentation, F_OK) == -1 && errno == ENOENT);
            [initial childAdmissionV1:refused reply:^(int result, int state, pid_t pid) { code = result; assert(state == 0 && pid == 0); }];
            assert(code == ENOENT);
            const herdr_process_slot repeated[] = {{50, 0}, {50, FD_CLOEXEC}};
            [initial prepareRegisteredChildV2:NSUUID.UUID image:@"broker-admission-fixture" argv:arguments cwd:directory env:environment handles:handles
                                        slots:[NSData dataWithBytes:repeated length:sizeof(repeated)] executable:nil continuation:nil reply:^(int result, NSFileHandle *stream, NSFileHandle *stderrStream) {
                code = result; assert(!stream && !stderrStream);
            }];
            assert(code == EINVAL && atomic_load(&workerObservations) == 0);
            if (preopen) {
                const herdr_process_directory_slot label = {52, sizeof(preopenLabel)};
                const herdr_process_slot base[] = {{50, 0}, {51, FD_CLOEXEC}, {52, preopenExec && !preopenExecEmpty ? 0 : FD_CLOEXEC}, {53, FD_CLOEXEC}};
                const herdr_process_directory_slot aliasLabel = {53, -1};
                const size_t baseSize = (preopenExec ? 4 : 3) * sizeof(base[0]);
                NSMutableData *annotated = [NSMutableData dataWithBytes:base length:baseSize];
                [annotated appendBytes:&label length:sizeof(label)];
                [annotated appendBytes:preopenLabel length:sizeof(preopenLabel)];
                if (preopenExec) [annotated appendBytes:&aliasLabel length:sizeof(aliasLabel)];
                NSArray *notDirectories = [handles arrayByAddingObject:file];
                if (preopenExec) notDirectories = [notDirectories arrayByAddingObject:file];
                [initial prepareRegisteredChildV2:NSUUID.UUID image:@"broker-admission-fixture" argv:arguments cwd:directory
                                                 env:environment handles:notDirectories slots:annotated executable:nil continuation:nil
                                             reply:^(int result, NSFileHandle *stream, NSFileHandle *stderrStream) {
                    code = result; assert(!stream && !stderrStream);
                }];
                assert(code == ENOTDIR && atomic_load(&workerObservations) == 0);
                NSString *cap = [home stringByAppendingPathComponent:@"capability"];
                NSString *renamed = [home stringByAppendingPathComponent:@"cap-moved"];
                assert(mkdir(cap.fileSystemRepresentation, 0700) == 0);
                int capFD = open(cap.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
                assert(capFD >= 0);
                int inside = openat(capFD, "cap-witness", O_CREAT | O_WRONLY | O_EXCL, 0600);
                assert(inside >= 0 && write(inside, "R", 1) == 1 && close(inside) == 0);
                assert(rename(cap.fileSystemRepresentation, renamed.fileSystemRepresentation) == 0);
                assert(mkdir(cap.fileSystemRepresentation, 0700) == 0);
                int decoy = open([cap stringByAppendingPathComponent:@"cap-witness"].fileSystemRepresentation,
                                 O_CREAT | O_WRONLY | O_EXCL, 0600);
                assert(decoy >= 0 && write(decoy, "X", 1) == 1 && close(decoy) == 0);
                NSFileHandle *capability = [[NSFileHandle alloc] initWithFileDescriptor:capFD closeOnDealloc:YES];
                handles = [handles arrayByAddingObject:capability];
                if (preopenExec) handles = [handles arrayByAddingObject:capability];
                NSMutableData *invalid = [annotated mutableCopy];
                ((char *)invalid.mutableBytes)[baseSize + sizeof(label)] = '\0';
                [initial prepareRegisteredChildV2:NSUUID.UUID image:@"broker-admission-fixture" argv:arguments cwd:directory
                                                 env:environment handles:handles slots:invalid executable:nil continuation:nil
                                             reply:^(int result, NSFileHandle *stream, NSFileHandle *stderrStream) {
                    code = result; assert(!stream && !stderrStream);
                }];
                assert(code == EINVAL && atomic_load(&workerObservations) == 0);
                fault.substituteSlots = [annotated subdataWithRange:NSMakeRange(0, annotated.length - 1)];
                [initial prepareRegisteredChildV2:NSUUID.UUID image:@"broker-admission-fixture" argv:arguments cwd:directory
                                                 env:environment handles:handles slots:annotated executable:nil continuation:nil
                                             reply:^(int result, NSFileHandle *stream, NSFileHandle *stderrStream) {
                    code = result; assert(!stream && !stderrStream);
                }];
                assert(code == EINVAL && atomic_load(&workerObservations) == 0);
                fault.substituteSlots = nil;
                environment = [environment arrayByAddingObject:@"TYPED_PREOPEN=1"];
                if (namedFile) environment = [environment arrayByAddingObject:@"TYPED_NAMED_FILE=1"];
                slots = annotated;
            }
            if (exactFDs || exactExec) {
                const herdr_process_slot base[] = {{1, HERDR_PROCESS_WRITE}, {50, FD_CLOEXEC | HERDR_PROCESS_READ}};
                const herdr_process_directory_slot exact = {-1, HERDR_PROCESS_EXACT_FDS};
                NSMutableData *annotated = [NSMutableData dataWithBytes:base length:sizeof(base)];
                [annotated appendBytes:&exact length:sizeof(exact)];
                [initial prepareRegisteredChildV2:NSUUID.UUID image:@"broker-admission-fixture" argv:arguments cwd:directory
                                             env:environment handles:@[file, handles[1]] slots:annotated executable:nil continuation:nil
                                             reply:^(int result, NSFileHandle *stream, NSFileHandle *stderrStream) {
                    code = result; assert(!stream && !stderrStream);
                }];
                assert(code == EACCES && atomic_load(&workerObservations) == 0);
                slots = annotated;
                environment = [environment arrayByAddingObject:@"TYPED_EXACT_FDS=1"];
            }
            int fd = -1, err = -1;
            HerdrRegisteredChild *client = nil;
            void *hostJob = NULL;
            if (exactFDs) {
                const char *args[] = {arguments[0].UTF8String, arguments[1].UTF8String, arguments[2].UTF8String, NULL};
                const char *envp[] = {environment[0].UTF8String, environment[1].UTF8String,
                                      heldImage ? "TYPED_HELD_IMAGE=1" : NULL, "REPEATED=one", "REPEATED=two", NULL};
                int imageFD = -1;
                if (heldImage) {
                    NSString *image = [home stringByAppendingPathComponent:@"guest.wasm"];
                    NSData *original = wasmkitImage ? [NSData dataWithContentsOfFile:@(getenv("BROKER_WASM_FIXTURE") ?: "")] :
                        [NSData dataWithBytes:"\0asm" length:4];
                    assert(original.length > 0 && [original writeToFile:image atomically:NO]);
                    imageFD = open(image.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
                    assert(imageFD >= 0 && lseek(imageFD, 3, SEEK_SET) == 3);
                    assert(unlink(image.fileSystemRepresentation) == 0);
                    assert([[NSData dataWithBytes:"WRNG" length:4] writeToFile:image atomically:NO]);
                    int writeOnly = open(image.fileSystemRepresentation, O_WRONLY | O_CLOEXEC);
                    assert(writeOnly >= 0);
                    NSFileHandle *wrongMode = [[NSFileHandle alloc] initWithFileDescriptor:writeOnly closeOnDealloc:YES];
                    for (NSFileHandle *invalid in @[directory, wrongMode]) {
                        [initial prepareRegisteredChildV2:NSUUID.UUID image:@"broker-admission-fixture" argv:arguments cwd:directory
                            env:environment handles:handles slots:slots executable:invalid continuation:nil reply:^(int result, NSFileHandle *stream, NSFileHandle *errors) {
                                code = result; assert(!stream && !errors);
                            }];
                        assert(code == (invalid == directory ? EINVAL : EACCES) && atomic_load(&workerObservations) == 0);
                    }
                }
                const herdr_process_descriptor descriptors[] = {
                    {inherited, 1, HERDR_PROCESS_WRITE}, {alias, 50, FD_CLOEXEC | HERDR_PROCESS_READ}
                };
                const herdr_process_directory_slot exact = {-1, HERDR_PROCESS_EXACT_FDS};
                int prepareError = -1;
                __block NSXPCConnection *clientConnection;
                NSXPCListenerEndpoint *clientEndpoint = clientListener.endpoint;
                __block atomic_bool lostFirstHop = false;
                if (hostClient) {
                    void *scope = herdr_host_registered_scope();
                    assert(scope);
                    dispatch_semaphore_t prepared = dispatch_semaphore_create(0);
                    __block void *lease = NULL;
                    __block int error = -1;
                    const char *const *arguments = args, *const *environment = envp;
                    const herdr_process_descriptor *slots = descriptors;
                    const char *image = hostJSC ? "wasm-jsc" : "wasmkit";
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                        if (hostJSC) {
                            const uint8_t empty[] = {0, 'a', 's', 'm', 1, 0, 0, 0};
                            int invalid = openat(cwdFD, "no-entry", O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
                            assert(invalid >= 0 && write(invalid, empty, sizeof(empty)) == sizeof(empty));
                            void *rejected = NULL;
                            assert(herdr_host_prepare_registered_child(scope, image, arguments, cwdFD, invalid, environment,
                                slots, 2, &exact, sizeof(exact), &rejected) == ENOEXEC && !rejected);
                            assert(atomic_load(&workerObservations) == 0 && close(invalid) == 0);
                        }
                        error = herdr_host_prepare_registered_child(scope, image, arguments, cwdFD, imageFD, environment,
                            slots, 2, &exact, sizeof(exact), &lease);
                        if (hostRetired) {
                            assert(error == 0 && lease);
                            unsigned observations = atomic_load(&workerObservations);
                            assert(observations == 1);
                            herdr_host_retire_registered_scope(scope);
                            herdr_host_retire_registered_scope(scope);
                            pid_t rejected = -1;
                            assert(herdr_host_commit_registered_child(lease, &rejected) == ESRCH && rejected == 0);
                            assert(herdr_host_reap_registered_child(lease, &rejected) == -ECHILD);
                            void *late = NULL;
                            assert(herdr_host_prepare_registered_child(scope, "wasmkit", arguments, cwdFD, imageFD, environment,
                                slots, 2, &exact, sizeof(exact), &late) == ECANCELED && !late);
                            assert(atomic_load(&workerObservations) == observations);
                        }
                        dispatch_semaphore_signal(prepared);
                    });
                    dispatch_semaphore_wait(prepared, DISPATCH_TIME_FOREVER);
                    hostJob = lease;
                    herdr_host_release_registered_scope(scope);
                    if (error) fprintf(stderr, "host registered prepare: %d\n", error);
                    assert(hostJob && error == 0);
                } else {
                    client = herdr_prepare_registered_child(^id<HerdrSpawnBrokerWire> {
                        if (!clientEndpoint) return initial;
                        if (atomic_exchange(&lostFirstHop, false)) {
                            clientConnection = nil;
                            return nil; // No receipt yet. The caller must keep the same request.
                        }
                        if (!clientConnection) clientConnection = connect_endpoint(clientEndpoint);
                        return [clientConnection synchronousRemoteObjectProxyWithErrorHandler:^(NSError *failure) {
                            atomic_store(&lostFirstHop, true);
                        }];
                    }, wasmkitImage ? "wasmkit" : "broker-admission-fixture", args, cwdFD, imageFD, envp,
                       descriptors, 2, &exact, sizeof(exact), nil, &prepareError);
                    assert(client && prepareError == 0);
                }
                assert(fcntl(inherited, F_GETFD) >= 0 && fcntl(cwdFD, F_GETFD) >= 0);
                if (heldImage) assert(lseek(imageFD, 0, SEEK_CUR) == 3 && close(imageFD) == 0);
            } else {
                [initial prepareRegisteredChildV2:request image:@"broker-admission-fixture" argv:arguments cwd:directory env:environment handles:handles slots:slots executable:nil continuation:nil
                                             reply:^(int result, NSFileHandle *stream, NSFileHandle *stderrStream) {
                    code = result; output = stream; errors = stderrStream;
                }];
                assert(code == 0 && output && errors);
                assert(herdr_copy_pane_channels(output, errors, YES, &fd, &err) == 0);
            }
            if (namedFile) {
                NSFileHandle *capability = handles.lastObject;
                assert(symlinkat("../moved/cwd-witness", capability.fileDescriptor, "escape") == 0);
                assert(symlinkat("cap-witness", capability.fileDescriptor, "alias") == 0);
                NSXPCConnection *attached = connect_endpoint(leasedEndpoint);
                id<HerdrSpawnBrokerWire> grant = broker_proxy(attached);
                for (NSString *path in @[@"cap-witness", @"alias"]) {
                    [grant openReadOnlyFileV1:capability path:path follow:YES reply:^(int result, NSFileHandle *opened) {
                        char witness = 0;
                        code = result;
                        assert(!result && opened && pread(opened.fileDescriptor, &witness, 1, 0) == 1 && witness == 'R');
                        assert((fcntl(opened.fileDescriptor, F_GETFL) & O_ACCMODE) == O_RDONLY);
                    }];
                    assert(code == 0);
                }
                [grant openReadOnlyFileV1:capability path:@"alias" follow:NO reply:^(int result, NSFileHandle *opened) {
                    code = result; assert(!opened);
                }];
                assert(code == ELOOP || code == EMLINK);
                for (NSString *path in @[@"escape", @"../moved/cwd-witness", moved]) {
                    [grant openReadOnlyFileV1:capability path:path follow:YES reply:^(int result, NSFileHandle *opened) {
                        code = result; assert(!opened);
                    }];
                    assert(code == EPERM || code == EINVAL);
                }
                int outsideFD = open(cwd.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
                assert(outsideFD >= 0);
                NSFileHandle *outside = [[NSFileHandle alloc] initWithFileDescriptor:outsideFD closeOnDealloc:YES];
                [grant openReadOnlyFileV1:outside path:@"cwd-witness" follow:YES reply:^(int result, NSFileHandle *opened) {
                    code = result; assert(!opened);
                }];
                assert(code == EPERM);
                [initial openReadOnlyFileV1:capability path:@"cap-witness" follow:YES reply:^(int result, NSFileHandle *opened) {
                    code = result; assert(!opened);
                }];
                assert(code == ESRCH);
                [attached invalidate];
            }
            assert(access(movedMarker.fileSystemRepresentation, F_OK) == -1 && errno == ENOENT);
            if (hostRetired) {
                herdr_host_release_registered_child(hostJob);
                const char *line = "process-broker-typed-host-retired-ok\n";
                assert(write(STDOUT_FILENO, line, strlen(line)) == (ssize_t)strlen(line));
                _Exit(0);
            }
            if (hostJob) {
                pid_t admitted = 0, repeated = 0;
                assert(herdr_host_commit_registered_child(hostJob, &admitted) == 0 && admitted >= 128);
                assert(herdr_host_commit_registered_child(hostJob, &repeated) == 0 && repeated == admitted);
                logicalPID = admitted;
            } else if (client) {
                pid_t admitted = 0, repeated = 0;
                if (dropClientCommit) assert([client commit:&admitted] == EINPROGRESS && admitted == 0);
                assert([client commit:&admitted] == 0 && admitted >= 128);
                assert([client commit:&repeated] == 0 && repeated == admitted);
                logicalPID = admitted;
            } else {
                [initial commitChildV1:request reply:^(int result) { code = result; }];
                assert(code == 0);
                [initial childAdmissionV1:request reply:^(int result, int state, pid_t pid) {
                    code = result; assert(state == HerdrChildCommitted); logicalPID = pid;
                }];
                assert(code == 0 && logicalPID > 0);
            }
            if (client || hostJob) {
                int ready = 0;
                while ((ready = hostJob ? herdr_host_peek_registered_child(hostJob) : [client peek]) == 0) usleep(10000);
                assert(ready == 1 && (hostJob ? herdr_host_peek_registered_child(hostJob) : [client peek]) == 1);
            }
            code = 0;
            while (code == 0) { // A slow receiver may still be on its way to a terminal receipt.
                if (client || hostJob) {
                    int status = -1;
                    code = hostJob ? herdr_host_reap_registered_child(hostJob, &status) : [client reap:&status];
                    if (code == 1) assert(status == W_EXITCODE(127, 0));
                } else {
                    [initial reapPidV1:logicalPID reply:^(int result, int status) {
                        code = result; if (result == 1) assert(status == W_EXITCODE(127, 0));
                    }];
                }
                if (code == 0) usleep(10000);
            }
            assert(code == 1);
            if (client || hostJob) {
                int status = -1;
                code = hostJob ? herdr_host_reap_registered_child(hostJob, &status) : [client reap:&status];
                assert(status == -1);
                if (hostJob) herdr_host_release_registered_child(hostJob);
            } else [initial reapPidV1:logicalPID reply:^(int result, int status) { code = result; }];
            assert(code == -ECHILD);
            assert(lseek(inherited, 0, SEEK_CUR) == (reexec && !reexecLive && !exactExec ? 2 : 3));
            if (exactExec) {
                char bytes[4];
                assert(pread(inherited, bytes, sizeof(bytes), 0) == sizeof(bytes) && !memcmp(bytes, "AXYD", sizeof(bytes)));
            }
            assert(atomic_load(&workerObservations) == 1);
            if (reexec) {
                char report[3];
                size_t count = 0;
                ssize_t readCount;
                while (count < sizeof(report) && (readCount = read(fd, report + count, sizeof(report) - count)) > 0)
                    count += (size_t)readCount;
                assert(count == 2 && readCount == 0 && !memcmp(report, "ER", 2));
                assert(read(err, report, sizeof(report)) == 0);
                [initial childAdmissionV1:request reply:^(int result, int state, pid_t pid) {
                    assert(result == 0 && state == HerdrChildCommitted && pid == logicalPID);
                }];
            }
            assert(access(marker.fileSystemRepresentation, F_OK) == -1 && errno == ENOENT);
            NSString *witness = reexec ? [NSString stringWithFormat:@"%d", logicalPID] : @"B";
            assert([[NSData dataWithContentsOfFile:movedMarker] isEqualToData:[witness dataUsingEncoding:NSUTF8StringEncoding]]);
            if (namedFile) assert(unlink(namedInput.fileSystemRepresentation) == 0 && unlink(unlistedInput.fileSystemRepresentation) == 0);
            close(fd); close(err);
            const char *line = preopenExecEmpty ? "process-broker-typed-exec-preopen-empty-ok\n" :
                preopenExec ? "process-broker-typed-exec-preopen-ok\n" :
                preopen ? "process-broker-typed-preopen-ok\n" :
                reexecLive ? "process-broker-typed-exec-live-fds-ok\n" :
                exactExec ? "process-broker-typed-exec-exact-fds-ok\n" : reexec ? "process-broker-typed-exec-ok\n" :
                hostJSC ? "process-broker-typed-host-jsc-ok\n" :
                hostClient ? "process-broker-typed-host-wasmkit-ok\n" :
                wasmkitImage ? "process-broker-typed-client-wasmkit-ok\n" :
                heldImage ? "process-broker-typed-client-image-ok\n" :
                dropClientCommit ? "process-broker-typed-client-reconnect-ok\n" :
                exactFDs ? "process-broker-typed-exact-fds-ok\n" : "process-broker-typed-root-ok\n";
            assert(write(STDOUT_FILENO, line, strlen(line)) == (ssize_t)strlen(line));
            _Exit(0);
        }
        NSString *missingHome = [home stringByAppendingPathComponent:@"missing-home"];
        [initial prepareChildV1:refused command:@"broker-admission-fixture" cwd:cwd
                            env:@[[NSString stringWithFormat:@"HOME=%@", missingHome]] cols:80 rows:24 tty:NO separateStderr:YES
                          reply:^(int result, NSFileHandle *stream, NSFileHandle *stderrStream) {
            code = result; assert(!stream && !stderrStream);
        }];
        assert(code > 0 && code != EINPROGRESS);
        int refusal = code;
        [initial commitChildV1:refused reply:^(int result) { code = result; }];
        assert(code == refusal);
        [initial childAdmissionV1:refused reply:^(int result, int state, pid_t pid) { code = result; decision = state; assert(pid == 0); }];
        assert(code == refusal && decision == 0);
        [initial releaseChild:refused.UUIDString];
        assert(access(marker.fileSystemRepresentation, F_OK) == -1 && errno == ENOENT);
        NSMutableArray<NSString *> *environment = [NSMutableArray arrayWithObject:[NSString stringWithFormat:@"HOME=%@", home]];
        if (simulateExecutorDeath) [environment addObject:@"HERDR_FIXTURE_HOLD_EXIT=1"];
        [initial prepareChildV1:request command:@"broker-admission-fixture" cwd:cwd env:environment
                           cols:80 rows:24 tty:NO separateStderr:YES reply:^(int result, NSFileHandle *stream, NSFileHandle *stderrStream) {
            code = result; output = stream; errors = stderrStream;
        }];
        if (wrongPeerPID) {
            assert(code == EPROTO && !output && !errors);
            assert(atomic_load(&workerObservations) == 0 && atomic_load(&workerDisconnects) == 1);
            [initial commitChildV1:request reply:^(int result) { code = result; }];
            assert(code == EPROTO);
            assert(access(marker.fileSystemRepresentation, F_OK) == -1 && errno == ENOENT);
            const char *line = "process-broker-peer-refusal-ok\n";
            assert(write(STDOUT_FILENO, line, strlen(line)) == (ssize_t)strlen(line));
            _Exit(0);
        }
        assert(code == 0 && output && errors);
        if (reconnectLease) {
            assert(leasedEndpoint);
            NSXPCConnection *attached = connect_endpoint(leasedEndpoint);
            NSUUID *nestedRequest = NSUUID.UUID;
            [broker_proxy(attached) prepareChildV1:nestedRequest command:@"broker-admission-fixture" cwd:cwd
                                         env:@[[NSString stringWithFormat:@"HOME=%@", missingHome]] cols:80 rows:24 tty:NO separateStderr:YES
                                       reply:^(int result, NSFileHandle *stream, NSFileHandle *stderrStream) {
                code = result; assert(!stream && !stderrStream);
            }];
            assert(code > 0 && code != ESRCH && code != EINPROGRESS);
            int refusal = code;
            [attached invalidate];
            NSXPCConnection *replacement = connect_endpoint(leasedEndpoint);
            [broker_proxy(replacement) childAdmissionV1:nestedRequest reply:^(int result, int state, pid_t pid) { code = result; decision = state; assert(pid == 0); }];
            assert(code == refusal && decision == 0);
            [initial childAdmissionV1:nestedRequest reply:^(int result, int state, pid_t pid) { code = result; assert(pid == 0); }];
            assert(code == ESRCH);
            dispatch_semaphore_t detached = dispatch_semaphore_create(0);
            void (^closed)(void) = ^{ dispatch_semaphore_signal(detached); };
            replacement.interruptionHandler = closed;
            replacement.invalidationHandler = closed;
            [initial releaseChild:request.UUIDString];
            assert(dispatch_semaphore_wait(detached, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);
            NSXPCConnection *stale = connect_endpoint(leasedEndpoint);
            __block BOOL transportRefused = NO;
            id<HerdrSpawnBrokerWire> staleProxy = [stale synchronousRemoteObjectProxyWithErrorHandler:^(NSError *error) { transportRefused = YES; }];
            [staleProxy childAdmissionV1:nestedRequest reply:^(int result, int state, pid_t pid) { assert(NO); }];
            assert(transportRefused);
            [stale invalidate];
            assert(access(marker.fileSystemRepresentation, F_OK) == -1 && errno == ENOENT);
            const char *line = "process-broker-lease-reconnect-ok\n";
            assert(write(STDOUT_FILENO, line, strlen(line)) == (ssize_t)strlen(line));
            _Exit(0);
        }
        int fd = -1, err = -1;
        assert(herdr_copy_pane_channels(output, errors, YES, &fd, &err) == 0);
        [initial childAdmissionV1:request reply:^(int result, int state, pid_t pid) { code = result; decision = state; assert(pid == 0); }];
        assert(code == 0 && decision == HerdrChildPrepared);
        [initial prepareChildV1:request command:@"different-command" cwd:cwd env:@[] cols:80 rows:24 tty:NO separateStderr:YES
                         reply:^(int result, NSFileHandle *stream, NSFileHandle *stderrStream) {
            code = result; assert(!stream && !stderrStream);
        }];
        assert(code == EALREADY);
        assert(access(marker.fileSystemRepresentation, F_OK) == -1 && errno == ENOENT);

        NSXPCConnection *outsider = connect_broker(other);
        [broker_proxy(outsider) commitChildV1:request reply:^(int result) { code = result; }];
        assert(code == ESRCH);
        [initial claimPaneCommitV1:request reply:^(int result) { code = result; }];
        assert(code == ESRCH); // Knowing a request does not own the final hop.
        if (dropBeforeClaim || invalidCompletion) {
            int refusal = invalidCompletion ? EPROTO : EPIPE;
            [initial commitChildV1:request reply:^(int result) { code = result; }];
            assert(code == refusal && atomic_load(&workerDisconnects) == 1);
            [first invalidate];
            NSXPCConnection *second = connect_broker(listener);
            id<HerdrSpawnBrokerWire> recovered = broker_proxy(second);
            [recovered childAdmissionV1:request reply:^(int result, int state, pid_t pid) { code = result; decision = state; assert(pid == 0); }];
            assert(code == refusal && decision == 0);
            [recovered reapPidV1:0 reply:^(int result, int status) { code = result; }];
            assert(code == -ECHILD);
            assert(access(marker.fileSystemRepresentation, F_OK) == -1 && errno == ENOENT);
            close(fd); close(err);
            const char *line = "process-broker-preclaim-release-ok\n";
            assert(write(STDOUT_FILENO, line, strlen(line)) == (ssize_t)strlen(line));
            _Exit(0);
        }
        if (dropWorkerReply || simulateExecutorDeath) {
            [initial commitChildV1:request reply:^(int result) { code = result; }];
            assert(code == 0);
            [first invalidate];
            NSXPCConnection *second = connect_broker(listener);
            id<HerdrSpawnBrokerWire> recovered = broker_proxy(second);
            [recovered childAdmissionV1:request reply:^(int result, int state, pid_t pid) { code = result; decision = state; logicalPID = pid; }];
            assert(code == 0 && decision == HerdrChildCommitted && logicalPID > 0);
            [recovered commitChildV1:request reply:^(int result) { code = result; }];
            assert(code == 0);
            struct pollfd pending = { .fd = fd, .events = POLLIN };
            assert(poll(&pending, 1, 0) == 0); // The extra writer still suppresses EOF.
            if (deathAfterSignal) {
                void *scope = (__bridge void *)broker;
                assert(herdr_host_process_control(scope, HERDR_PROCESS_SIGNAL, logicalPID, SIGTERM) == 0);
                assert(herdr_host_process_control(scope, HERDR_PROCESS_SIGNAL, logicalPID, 0) == 0);
                [workerConnection invalidate];
                [recovered reapPidV1:logicalPID reply:^(int result, int status) { code = result; assert(status == 0); }];
                assert(code == 0); // Transport loss alone must not finish wait.
                executorExit(observedAfterSignal ? SIGKILL : -1);
            }
            [recovered reapPidV1:logicalPID reply:^(int result, int status) {
                code = result;
                if (result == 1 && simulateExecutorDeath) {
                    assert(WIFSIGNALED(status) && WTERMSIG(status) == (deathAfterSignal && !observedAfterSignal ? SIGTERM : SIGKILL));
                } else if (result == 1) assert(WIFEXITED(status) && WEXITSTATUS(status) == 3);
            }];
            assert(code == 1);
            [recovered reapPidV1:logicalPID reply:^(int result, int status) { code = result; }];
            assert(code == -ECHILD);
            assert([[NSData dataWithContentsOfFile:marker] isEqualToData:[NSData dataWithBytes:"B" length:1]]);
            const char *line = simulateExecutorDeath ? "process-broker-executor-death-ok\n" : "process-broker-final-hop-status-ok\n";
            assert(write(STDOUT_FILENO, line, strlen(line)) == (ssize_t)strlen(line));
            _Exit(0);
        }
        // Ignore the receipt. Independent observation of the file proves the
        // guest entered, while the extra writer holds the socket open.
        [[first remoteObjectProxyWithErrorHandler:^(NSError *failure) {}] commitChildV1:request reply:^(int result) {}];
        for (unsigned i = 0; i < 100 && access(marker.fileSystemRepresentation, F_OK); i++) usleep(10000);
        assert(access(marker.fileSystemRepresentation, F_OK) == 0);
        [first invalidate];

        NSXPCConnection *second = connect_broker(listener);
        id<HerdrSpawnBrokerWire> recovered = broker_proxy(second);
        for (unsigned i = 0; i < 100; i++) {
            [recovered childAdmissionV1:request reply:^(int result, int state, pid_t pid) { code = result; decision = state; logicalPID = pid; }];
            if (code != EINPROGRESS) break;
            usleep(10000);
        }
        assert(code == 0 && decision == HerdrChildCommitted && logicalPID > 0);
        [broker_proxy(outsider) reapPidV1:logicalPID reply:^(int result, int status) { code = result; }];
        assert(code == -ECHILD);
        [recovered commitChildV1:request reply:^(int result) { code = result; }];
        assert(code == 0);
        __block int status = -1;
        for (unsigned i = 0; i < 100 && status == -1; i++) {
            [recovered pollChild:request.UUIDString reply:^(int result, int value) {
                assert(result == 0 || result == 1);
                if (result == 1) status = value;
            }];
            if (status == -1) usleep(10000);
        }
        assert(status == 3);
        // Once observed, terminal status must outlive its execution connection.
        [workerConnection invalidate];
        NSXPCConnection *third = connect_broker(listener);
        id<HerdrSpawnBrokerWire> racing = broker_proxy(third);
        dispatch_group_t reaps = dispatch_group_create();
        __block int firstReap = -1, secondReap = -1;
        dispatch_group_async(reaps, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            [recovered reapPidV1:logicalPID reply:^(int result, int value) { firstReap = result; if (result == 1) assert(value == W_EXITCODE(3, 0)); }];
        });
        dispatch_group_async(reaps, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            [racing reapPidV1:logicalPID reply:^(int result, int value) { secondReap = result; if (result == 1) assert(value == W_EXITCODE(3, 0)); }];
        });
        assert(dispatch_group_wait(reaps, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
        assert((firstReap == 1 && secondReap == -ECHILD) || (firstReap == -ECHILD && secondReap == 1));
        [racing reapPidV1:logicalPID reply:^(int result, int value) { code = result; }];
        assert(code == -ECHILD);
        [racing pollChild:request.UUIDString reply:^(int result, int value) { code = result; }];
        assert(code == -ESRCH);
        [racing commitChildV1:request reply:^(int result) { code = result; }];
        assert(code == 0);
        [racing childAdmissionV1:request reply:^(int result, int state, pid_t pid) {
            code = result; assert(state == HerdrChildCommitted && pid == logicalPID);
        }];
        assert(code == 0);
        struct pollfd pending = { .fd = fd, .events = POLLIN };
        assert(poll(&pending, 1, 0) == 0);
        int inherited = atomic_exchange(&writer, -1);
        assert(inherited >= 0 && close(inherited) == 0);
        char byte;
        assert(read(fd, &byte, 1) == 0);
        assert([[NSData dataWithContentsOfFile:marker] isEqualToData:[NSData dataWithBytes:"B" length:1]]);
        close(fd); close(err);
        const char *line = "process-broker-admission-ok\n";
        assert(write(STDOUT_FILENO, line, strlen(line)) == (ssize_t)strlen(line));
        // No process is available to kill in the in-process worker fixture.
        _Exit(0);
    }
}
