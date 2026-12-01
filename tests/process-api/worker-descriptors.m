// SPDX-License-Identifier: 0BSD
#import "../../native-deps/herdr-parallel-port/PaneWire.h"
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <unistd.h>

// Both NSXPC hops carry the same open descriptions. Ascending entries give
// stable guest slots; security-scope data or paths cannot replace these FDs.
typedef struct { int slot, flags; } descriptor_slot;

@protocol DescriptorWire
- (void)inherit:(NSArray<NSFileHandle *> *)handles slots:(NSData *)slots reply:(void (^)(int))reply;
@end

@interface DescriptorReceiver : NSObject <DescriptorWire, NSXPCListenerDelegate>
@property(nonatomic, strong) NSXPCConnection *next;
@property(nonatomic) herdr_process_descriptor *owned;
@end

static NSXPCInterface *descriptor_interface(void) {
    NSXPCInterface *interface = [NSXPCInterface interfaceWithProtocol:@protocol(DescriptorWire)];
    [interface setClasses:[NSSet setWithObjects:NSArray.class, NSFileHandle.class, nil]
               forSelector:@selector(inherit:slots:reply:) argumentIndex:0 ofReply:NO];
    return interface;
}

@implementation DescriptorReceiver
- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)connection {
    (void)listener;
    connection.exportedInterface = descriptor_interface();
    connection.exportedObject = self;
    [connection resume];
    return YES;
}
- (void)inherit:(NSArray<NSFileHandle *> *)handles slots:(NSData *)slots reply:(void (^)(int))reply {
    descriptor_slot entries[4];
    if (handles.count != 4 || slots.length != sizeof(entries)) { reply(EINVAL); return; }
    herdr_process_descriptor received[4], copies[4];
    [slots getBytes:entries length:sizeof(entries)];
    for (size_t i = 0; i < 4; i++)
        received[i] = (herdr_process_descriptor){handles[i].fileDescriptor, entries[i].slot, entries[i].flags};
    int error = herdr_copy_process_descriptors(received, 4, copies);
    // Release every incoming transport duplicate before acknowledging adoption.
    for (NSFileHandle *handle in handles) [handle closeFile];
    if (error) { reply(error); return; }
    if (self.next) {
        NSMutableArray<NSFileHandle *> *forwarded = [NSMutableArray array];
        for (size_t i = 0; i < 4; i++)
            [forwarded addObject:[[NSFileHandle alloc] initWithFileDescriptor:copies[i].fd closeOnDealloc:YES]];
        __block int result = EPIPE;
        id<DescriptorWire> peer = [self.next synchronousRemoteObjectProxyWithErrorHandler:^(NSError *failure) { (void)failure; }];
        [peer inherit:forwarded slots:slots reply:^(int code) { result = code; }];
        for (NSFileHandle *handle in forwarded) [handle closeFile];
        reply(result);
    } else {
        memcpy(self.owned, copies, sizeof(copies));
        reply(0);
    }
}
@end

static NSXPCConnection *descriptor_link(NSXPCListener *listener, DescriptorReceiver *receiver) {
    listener.delegate = receiver;
    [listener resume];
    NSXPCConnection *connection = [[NSXPCConnection alloc] initWithListenerEndpoint:listener.endpoint];
    connection.remoteObjectInterface = descriptor_interface();
    [connection resume];
    return connection;
}

static int check_two_hops(int file, int alias) {
    int pair[2];
    if (pipe(pair) || fcntl(pair[0], F_SETFL, O_NONBLOCK) || lseek(file, 1, SEEK_SET) != 1) return 80;
    int writerAlias = dup(pair[1]);
    if (writerAlias < 0) return 81;
    herdr_process_descriptor owned[4];
    DescriptorReceiver *worker = [DescriptorReceiver new];
    worker.owned = owned;
    NSXPCListener *workerListener = NSXPCListener.anonymousListener;
    DescriptorReceiver *broker = [DescriptorReceiver new];
    broker.next = descriptor_link(workerListener, worker);
    NSXPCListener *brokerListener = NSXPCListener.anonymousListener;
    NSXPCConnection *caller = descriptor_link(brokerListener, broker);
    descriptor_slot entries[] = {{7, FD_CLOEXEC}, {8, 0}, {50, 0}, {51, FD_CLOEXEC}};
    NSFileHandle *(^borrow)(int) = ^(int fd) { return [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:NO]; };
    __block int result = EPIPE;
    id<DescriptorWire> peer = [caller synchronousRemoteObjectProxyWithErrorHandler:^(NSError *failure) { (void)failure; }];
    [peer inherit:@[borrow(file), borrow(alias), borrow(pair[1]), borrow(writerAlias)]
              slots:[NSData dataWithBytes:entries length:sizeof(entries)] reply:^(int code) { result = code; }];
    [caller invalidate];
    [broker.next invalidate];
    [brokerListener invalidate];
    [workerListener invalidate];
    if (result) { fprintf(stderr, "two-hop descriptor receipt: %d\n", result); return 82; }
    if (close(pair[1]) || close(writerAlias)) return 83;
    for (size_t i = 0; i < 4; i++)
        if (owned[i].slot != entries[i].slot || owned[i].flags != entries[i].flags ||
            fcntl(owned[i].fd, F_GETFD) != FD_CLOEXEC) return 84;
    char a, b;
    struct stat identity;
    if (fstat(owned[0].fd, &identity) || identity.st_nlink != 0 ||
        !(fcntl(owned[1].fd, F_GETFL) & O_NONBLOCK) ||
        read(owned[0].fd, &a, 1) != 1 || read(owned[1].fd, &b, 1) != 1 ||
        a != 'b' || b != 'c' || lseek(file, 0, SEEK_CUR) != 3) return 85;
    if (close(owned[2].fd) || read(pair[0], &a, 1) != -1 || errno != EAGAIN) return 86;
    if (write(owned[3].fd, "R", 1) != 1 || close(owned[3].fd) ||
        read(pair[0], &a, 1) != 1 || a != 'R' || read(pair[0], &a, 1) != 0) return 87;
    if (close(owned[0].fd) || close(owned[1].fd) || close(pair[0])) return 88;
    return 0;
}

// The parent opens these FDs before sandbox-exec denies vnode metadata.
static int check_sandboxed_stdio(void) {
    struct stat attributes;
    if (fstat(3, &attributes) != -1 || errno != EPERM ||
        fstat(4, &attributes) != -1 || errno != EPERM) return 89;
    const herdr_process_directory_slot exact = {-1, HERDR_PROCESS_EXACT_FDS};
    const herdr_process_slot streamSlots[] = {{1, HERDR_PROCESS_WRITE}, {2, HERDR_PROCESS_WRITE}};
    NSMutableData *wire = [NSMutableData dataWithBytes:streamSlots length:sizeof(streamSlots)];
    [wire appendBytes:&exact length:sizeof(exact)];
    NSFileHandle *(^borrow)(int) = ^(int fd) { return [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:NO]; };
    herdr_process_descriptor descriptors[2], owned[2];
    int error = herdr_decode_process_descriptors(@[borrow(3), borrow(4)], wire, descriptors);
    if (error) { fprintf(stderr, "sandboxed stdio adoption: %d\n", error); return 90; }
    if (herdr_copy_process_descriptors(descriptors, 2, owned)) return 91;
    if (write(owned[0].fd, "O", 1) != 1 || write(owned[1].fd, "E", 1) != 1) return 92;
    if (close(owned[0].fd) || close(owned[1].fd)) return 93;
    const herdr_process_slot notStdio = {7, HERDR_PROCESS_WRITE};
    wire = [NSMutableData dataWithBytes:&notStdio length:sizeof(notStdio)];
    [wire appendBytes:&exact length:sizeof(exact)];
    if (herdr_decode_process_descriptors(@[borrow(3)], wire, descriptors) != EPERM) return 94;
    const herdr_process_slot directoryAsOutput = {1, 0};
    wire = [NSMutableData dataWithBytes:&directoryAsOutput length:sizeof(directoryAsOutput)];
    [wire appendBytes:&exact length:sizeof(exact)];
    if (herdr_decode_process_descriptors(@[borrow(5)], wire, descriptors) != EINVAL) return 95;
    return puts("process-worker-sandboxed-stdio-ok") < 0;
}

int main(int argc, const char **argv) {
    if (argc == 2 && !strcmp(argv[1], "sandboxed-stdio")) {
        @autoreleasepool { return check_sandboxed_stdio(); }
    }
    if (argc != 2) return 64;
    char *path = strdup(argv[1]);
    if (!path) return 65;
    int fd = mkstemp(path);
    if (fd < 0 || unlink(path) || write(fd, "abcdef", 6) != 6 || lseek(fd, 1, SEEK_SET) != 1 ||
        fcntl(fd, F_SETFL, O_NONBLOCK)) return 66;
    free(path);
    int alias = dup(fd);
    if (alias < 0) return 67;
    herdr_process_descriptor source[] = {{fd, 7, FD_CLOEXEC}, {alias, 8, 0}};
    herdr_process_descriptor result[] = {{-1, -1, -1}, {-1, -1, -1}};
    source[1].slot = 7;
    if (herdr_copy_process_descriptors(source, 2, result) != EINVAL || result[0].fd != -1 || result[1].fd != -1) return 68;
    source[1].slot = 8;
    int firstFree = dup(fd);
    if (firstFree < 0 || close(firstFree)) return 69;
    source[1].fd = firstFree;
    if (herdr_copy_process_descriptors(source, 2, result) != EBADF || result[0].fd != -1 || result[1].fd != -1) return 70;
    source[1].fd = alias;
    struct rlimit original;
    if (getrlimit(RLIMIT_NOFILE, &original)) return 71;
    struct rlimit restricted = original;
    restricted.rlim_cur = (rlim_t)firstFree + 1;
    if (setrlimit(RLIMIT_NOFILE, &restricted)) return 71;
    int error = herdr_copy_process_descriptors(source, 2, result);
    if (setrlimit(RLIMIT_NOFILE, &original)) return 71;
    int stillFree = dup(fd);
    if (error != EMFILE || stillFree != firstFree || close(stillFree) || result[0].fd != -1 || result[1].fd != -1) return 71;
    if (herdr_copy_process_descriptors(source, 2, result)) return 72;
    if (result[0].fd == result[1].fd || result[0].slot != 7 || result[1].slot != 8 ||
        result[0].flags != FD_CLOEXEC || result[1].flags != 0) return 73;
    char first = 0, second = 0;
    if (fcntl(result[0].fd, F_GETFD) != FD_CLOEXEC || fcntl(result[1].fd, F_GETFD) != FD_CLOEXEC ||
        !(fcntl(result[0].fd, F_GETFL) & O_NONBLOCK) || !(fcntl(result[1].fd, F_GETFL) & O_NONBLOCK) ||
        read(result[0].fd, &first, 1) != 1 || read(result[1].fd, &second, 1) != 1 ||
        first != 'b' || second != 'c' || lseek(fd, 0, SEEK_CUR) != 3) return 74;
    if (close(result[0].fd) || close(result[1].fd)) return 75;
    NSFileHandle *handle = [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:NO];
    int channel = -1, errors = -1;
    if (herdr_copy_pane_channels(handle, nil, YES, &channel, &errors) != EPROTO || channel != -1 || errors != -1) return 76;
    if (herdr_copy_pane_channels(handle, nil, NO, &channel, &errors) || errors != -1) return 77;
    if (fcntl(channel, F_GETFD) != FD_CLOEXEC || read(channel, &first, 1) != 1 || first != 'd') return 78;
    if (close(channel)) return 79;
    @autoreleasepool {
        int transferred = check_two_hops(fd, alias);
        if (transferred) return transferred;
    }
    if (close(fd) || close(alias)) return 79;
    return puts("process-worker-descriptors-ok") < 0;
}
