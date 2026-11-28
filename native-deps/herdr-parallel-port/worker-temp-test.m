// Exercise the actual worker wire and registered native command over Foundation XPC on macOS.
#import "PaneWire.h"
#import "ios_system.h"
#include <assert.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <unistd.h>

@implementation UIPasteboard
+ (instancetype)generalPasteboard { return nil; }
@dynamic hasStrings, hasURLs, string, URL;
@end
void display_alert(NSString *title, NSString *message) { abort(); }

static NSString *expectedTemporaryDirectory;
__attribute__((visibility("default"), used)) int worker_temp_fixture(int argc, char **argv) {
    (void)argv;
    if (argc != 1) return 5;
    int marker = open("worker-entered", O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (marker < 0 || close(marker)) return 6;
    const char *process = getenv("TMPDIR");
    const char *command = ios_getenv("TMPDIR");
    if (!process || !command || strcmp(process, expectedTemporaryDirectory.UTF8String) || strcmp(command, process)) {
        fprintf(thread_stdout, "FAIL: inherited host TMPDIR reached the native command\n");
        return 1;
    }
    FILE *file = tmpfile();
    if (!file) { fprintf(thread_stdout, "FAIL: libc tmpfile errno=%d\n", errno); return 2; }
    assert(fputs("native-temporary-roundtrip", file) >= 0);
    rewind(file);
    char bytes[64] = {0};
    assert(fread(bytes, 1, sizeof(bytes) - 1, file) == 26);
    assert(strcmp(bytes, "native-temporary-roundtrip") == 0);
    assert(fclose(file) == 0);
    char temporary[PATH_MAX];
    size_t length = confstr(_CS_DARWIN_USER_TEMP_DIR, temporary, sizeof(temporary));
    if (!length || length > sizeof(temporary) || access(temporary, W_OK)) {
        fprintf(thread_stdout, "FAIL: Darwin user temporary directory is unavailable\n");
        return 3;
    }
    char template[PATH_MAX];
    int count = snprintf(template, sizeof(template), "%s/worker-temp.XXXXXX", temporary);
    assert(count >= 0 && (size_t)count < sizeof(template));
    int fd = mkstemp(template);
    if (fd < 0) { fprintf(thread_stdout, "FAIL: Darwin user temp create errno=%d\n", errno); return 4; }
    assert(unlink(template) == 0);
    assert(close(fd) == 0);
    fprintf(thread_stdout, "PASS: worker TMPDIR in libc and command environment, tmpfile roundtrip, Darwin user temp\n");
    return 0;
}
@interface WorkerTestListener : NSObject <NSXPCListenerDelegate>
@property(nonatomic, strong) dispatch_semaphore_t released;
@end
@implementation WorkerTestListener
- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)connection {
    (void)listener;
    connection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(HerdrPaneWire)];
    NSObject<HerdrPaneWire> *service = herdr_worker_service();
    connection.exportedObject = service;
    dispatch_semaphore_t released = self.released;
    connection.invalidationHandler = ^{ [service releasePane]; dispatch_semaphore_signal(released); };
    [connection resume];
    return YES;
}
@end

static int wait_for_output(int fd, int milliseconds) {
    struct pollfd pending = {.fd = fd, .events = POLLIN};
    return poll(&pending, 1, milliseconds);
}

static void timeout_handler(int signal) { (void)signal; _Exit(124); }
int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 3);
        bool drop = strcmp(argv[2], "drop") == 0;
        bool reconnect = strcmp(argv[2], "reconnect") == 0;
        assert(drop || reconnect || strcmp(argv[2], "commit") == 0);
        joinMainThread = false;
        signal(SIGALRM, timeout_handler);
        alarm(15);
        expectedTemporaryDirectory = NSTemporaryDirectory();
        NSURL *documents = [NSURL fileURLWithPath:@(argv[1]) isDirectory:YES];
        NSURL *probe = [documents URLByAppendingPathComponent:@".herdr-pane-access.temp-test" isDirectory:YES];
        NSError *error = nil;
        assert([[NSFileManager defaultManager] createDirectoryAtURL:probe withIntermediateDirectories:YES attributes:nil error:&error]);
        NSData *bookmark = [documents bookmarkDataWithOptions:NSURLBookmarkCreationMinimalBookmark includingResourceValuesForKeys:nil relativeToURL:nil error:&error];
        assert(bookmark);
        WorkerTestListener *delegate = [WorkerTestListener new];
        delegate.released = dispatch_semaphore_create(0);
        NSXPCListener *listener = [NSXPCListener anonymousListener];
        listener.delegate = delegate;
        [listener resume];
        NSXPCConnection *connection = [[NSXPCConnection alloc] initWithListenerEndpoint:listener.endpoint];
        connection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(HerdrPaneWire)];
        [connection resume];
        id<HerdrPaneWire> service = [connection synchronousRemoteObjectProxyWithErrorHandler:^(NSError *failure) {
            fprintf(stderr, "Worker XPC failed: %s\n", failure.description.UTF8String);
        }];
        NSString *inherited = [@"TMPDIR=" stringByAppendingString:[documents.path stringByAppendingPathComponent:@"missing-host-container/tmp"]];
        NSUUID *request = NSUUID.UUID;
        __block int code = -1;
        __block NSFileHandle *socket = nil;
        __block NSFileHandle *errors = nil;
        [service preparePaneV1:request command:@"worker-temp-fixture" cwd:bookmark home:bookmark documents:bookmark probe:probe.path
                           env:@[inherited, @"HERDR_IOS_PTY=0"] cols:80 rows:24 tty:NO separateStderr:YES
                         reply:^(int result, NSFileHandle *handle, NSFileHandle *errorHandle, int pid) {
            code = result;
            socket = handle;
            errors = errorHandle;
        }];
        if (code || !socket || !errors) { fprintf(stderr, "Worker prepare failed: %d\n", code); return 1; }
        code = -1;
        [service commitPaneV1:NSUUID.UUID reply:^(int result) { code = result; }];
        NSURL *marker = [documents URLByAppendingPathComponent:@"worker-entered"];
        if (code != ESRCH || wait_for_output(socket.fileDescriptor, 200) != 0 ||
            access(marker.fileSystemRepresentation, F_OK) == 0 || errno != ENOENT) return 2;
        if (drop) {
            [connection invalidate];
            if (dispatch_semaphore_wait(delegate.released, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC))) return 3;
            char byte;
            if (wait_for_output(socket.fileDescriptor, 2000) <= 0 || read(socket.fileDescriptor, &byte, 1) != 0 ||
                access(marker.fileSystemRepresentation, F_OK) == 0 || errno != ENOENT) return 4;
            puts("process-worker-wire-drop-ok");
            return 0;
        }
        if (reconnect) {
            // Model a client that lost the receipt without faking a process or
            // changing the worker protocol. Read the external effect first.
            id<HerdrPaneWire> unobserved = [connection remoteObjectProxyWithErrorHandler:^(NSError *failure) { (void)failure; }];
            [unobserved commitPaneV1:request reply:^(int result) { (void)result; }];
        } else {
            code = -1;
            [service commitPaneV1:request reply:^(int result) { code = result; }];
            if (code) return 5;
        }
        NSMutableData *output = [NSMutableData data];
        __block int status = -1;
        for (;;) {
            if (wait_for_output(socket.fileDescriptor, 2000) <= 0) return 7;
            char bytes[4096];
            ssize_t count = read(socket.fileDescriptor, bytes, sizeof(bytes));
            if (count < 0) return 8;
            if (!count) break;
            [output appendBytes:bytes length:(NSUInteger)count];
        }
        if (reconnect) {
            // The second connection cannot infer a failed launch from a lost
            // receipt: there is already an entry marker and complete output.
            if (access(marker.fileSystemRepresentation, F_OK) || output.length == 0) return 9;
            [connection invalidate];
            if (dispatch_semaphore_wait(delegate.released, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC))) return 3;
            NSXPCConnection *again = [[NSXPCConnection alloc] initWithListenerEndpoint:listener.endpoint];
            again.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(HerdrPaneWire)];
            [again resume];
            id<HerdrPaneWire> recovery = [again synchronousRemoteObjectProxyWithErrorHandler:^(NSError *failure) { (void)failure; }];
            code = EPIPE;
            [recovery commitPaneV1:request reply:^(int result) { code = result; }];
            [again invalidate];
            fprintf(stderr, "process-worker-wire-reconnect: marker=present output=%lu recovery=%d\n", (unsigned long)output.length, code);
            return code ? 10 : 11; // A commit acknowledgement alone is not a wait status.
        }
        for (int attempt = 0; attempt < 100 && status < 0; attempt++) {
            [service poll:^(int done, int result) { if (done == 1) status = result; }];
            if (status < 0) usleep(10000);
        }
        if (access(marker.fileSystemRepresentation, F_OK)) return 9;
        code = -1;
        [service commitPaneV1:request reply:^(int result) { code = result; }];
        if (code) return 6;
        [connection invalidate];
        fwrite(output.bytes, 1, output.length, stdout);
        NSString *text = [[NSString alloc] initWithData:output encoding:NSUTF8StringEncoding];
        if (status || ![text containsString:@"PASS: worker TMPDIR"]) return 1;
        return 0;
    }
}
