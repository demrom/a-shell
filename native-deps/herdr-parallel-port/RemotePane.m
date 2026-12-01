#import "PaneWire.h"
#import "HostPane.h"
#import "ios_system/ios_system.h"
#import "ios_system/ios_spawn.h"
#include "herdr_pane.h"
#include <errno.h>
#include <dirent.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <stdatomic.h>
#include <sys/proc.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

// Same transaction in both binaries; distinct ObjC class names also let the
// Foundation fixture link both sides without symbol collisions.
#define HerdrRegisteredChild HerdrHostRegisteredChild
#define herdr_prepare_registered_child herdr_prepare_host_registered_child
#define HERDR_REGISTERED_CHILD_IMPLEMENTATION
#import "RegisteredChild.h"
#undef HERDR_REGISTERED_CHILD_IMPLEMENTATION
#undef herdr_prepare_registered_child
#undef HerdrRegisteredChild

extern void herdr_extension_connect(void (^)(NSXPCConnection *, NSError *));
extern void herdr_extension_disconnect(NSXPCConnection *);
extern int herdr_extension_observe(NSXPCConnection *, pid_t, void (^)(int));


static const char *wasi_native_exec_image(const char *path);

static void log_host_library(const char *phase) {
    int saved = errno;
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library"];
    DIR *directory = opendir(path.fileSystemRepresentation);
    int error = directory ? 0 : errno;
    if (directory && closedir(directory)) error = errno;
    NSLog(@"Herdr host Library capability: phase=%s path=%@ read_error=%d", phase, path, error);
    errno = saved;
}

@interface RemotePane : NSObject
@property(nonatomic, strong) NSXPCConnection *connection;
@property(nonatomic, strong) id<HerdrPaneWire> proxy;
@property(nonatomic, strong) NSUUID *request;
@property(nonatomic, strong) NSFileHandle *output;
@property(nonatomic, strong) NSFileHandle *errorOutput;
@property(nonatomic, strong) NSFileHandle *completionReader;
@property(nonatomic, strong) NSFileHandle *completionWriter;
@property(nonatomic, strong) NSData *completion;
@property(nonatomic, copy) void (^retireBroker)(void);
// Zero: not observed. -1: observed without status. Otherwise kernel status + 1.
@property(atomic) int executorExit;
// Last acknowledged potentially terminating signal for this exact lease.
// Read and write under @synchronized(pane) to order it with the XPC reply.
@property(nonatomic) int acknowledgedSignal;
@property(atomic) BOOL interrupted;
@property(atomic) BOOL cancelled;
@property(nonatomic) BOOL wasPreparedAsWASI;
@property(nonatomic) BOOL brokerJobControl;
@property(nonatomic) pid_t kernelPID;
@property(nonatomic) int kernelIdentityError;
@property(nonatomic) struct timeval kernelStart;
@property(nonatomic) BOOL kernelStopped, kernelStopRequested, continuedPending;
@property(nonatomic) int stoppedPending, logicalStopSignal;
@property(nonatomic, strong) NSMutableArray<NSURL *> *directories;
@property(nonatomic, copy) NSString *probeDirectory;
@end
@implementation RemotePane
- (void)dealloc {
    if (_retireBroker) _retireBroker();
    [_output closeAndReturnError:NULL];
    [_errorOutput closeAndReturnError:NULL];
    // Only remove our empty disposable directory, never a project tree.
    if (_probeDirectory) rmdir(_probeDirectory.fileSystemRepresentation);
    log_host_library("before_scope_release");
    for (NSURL *url in _directories) {
        [url stopAccessingSecurityScopedResource];
        NSLog(@"Herdr host directory scope: phase=release url=%@", url.path);
    }
    log_host_library("after_scope_release");
}
@end

static int executor_info(pid_t pid, struct kinfo_proc *info) {
    int query[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
    size_t size = sizeof(*info);
    if (pid <= 0) return ESRCH;
    if (sysctl(query, 4, info, &size, NULL, 0)) return errno;
    return size == sizeof(*info) && info->kp_proc.p_pid == pid ? 0 : ESRCH;
}

// Called under the pane lock. Logical terminals own their job transitions;
// kernel terminals still observe stops initiated directly by the PTY driver.
static int observe_job_state(RemotePane *pane) {
    struct kinfo_proc info = {0};
    if (pane.executorExit || pane.cancelled || pane.interrupted) return ESRCH;
    if (pane.brokerJobControl) {
        return pane.kernelPID > 0 && pane.kernelPID == pane.connection.processIdentifier ? 0 : ESRCH;
    }
    if (pane.kernelIdentityError) return pane.kernelIdentityError;
    int error = executor_info(pane.kernelPID, &info);
    if (error) return error;
    struct timeval expected = pane.kernelStart;
    if (info.kp_proc.p_starttime.tv_sec != expected.tv_sec ||
        info.kp_proc.p_starttime.tv_usec != expected.tv_usec || info.kp_proc.p_stat == SZOMB) return ESRCH;
    BOOL stopped = info.kp_proc.p_stat == SSTOP;
    if (stopped && !pane.kernelStopped) {
        int reason = info.kp_proc.p_xstat;
        if (reason > 0 && reason < NSIG) {
            if (reason == SIGSTOP && pane.logicalStopSignal) reason = pane.logicalStopSignal;
            pane.stoppedPending = W_STOPCODE(reason);
        }
        pane.logicalStopSignal = 0;
    } else if (!stopped && pane.kernelStopped) {
        pane.kernelStopRequested = NO;
        pane.continuedPending = YES;
    }
    pane.kernelStopped = stopped;
    return 0;
}

@class SpawnBroker;
static NSData *terminal_stream_identity(int fd);
static int remote_pane_prepare(const char *, const char *, unsigned, unsigned, const char *const *, herdr_pane_options *, int *, void **, pid_t, NSUUID *, NSArray<NSString *> *, NSFileHandle *, NSArray<NSFileHandle *> *, NSData *, NSFileHandle *, NSFileHandle *, BOOL, int (^)(void), void (^)(SpawnBroker *));
static int remote_pane_commit(RemotePane *, BOOL tracked, BOOL *acknowledged);
static int remote_pane_poll_usage(void *, int *, struct rusage *, int *, BOOL, int *);

// Keep the broker namespace disjoint from legacy ios_system's 0..127 slots.
// Lease slots can be reused, but PIDs do not wrap into another process lifetime.
static _Atomic unsigned nextBrokerPID = 128;
static pid_t reserve_broker_pid(void) {
    unsigned candidate = atomic_load(&nextBrokerPID);
    while (candidate <= INT_MAX) {
        if (atomic_compare_exchange_weak(&nextBrokerPID, &candidate, candidate + 1)) return (pid_t)candidate;
    }
    return 0;
}

// The host owns this scope; a caller-supplied UUID selects a record, not a scope.
// Legacy children have no admission transition and are already dispatched.
@interface BrokerChild : NSObject
@property(nonatomic) void *job;
@property(nonatomic) BOOL host;
@property(nonatomic) BOOL parked;
@property(nonatomic) BOOL dispatchRequested;
@property(nonatomic) pid_t pid, parentPID, pgid, session;
// Serialized by the record, separately from domain membership and admission.
@property(nonatomic) int fileMask;
@property(nonatomic, strong) NSNumber *inheritedPriority;
@property(nonatomic) BOOL ignoreHup;
@property(nonatomic, copy) NSData *wasiSpawnSetup;
@property(nonatomic, copy) NSData *nativeSpawnSetup;
@property(atomic) BOOL processAdmitted;
@property(atomic, weak) RemotePane *executor;
@property(nonatomic, strong) NSUUID *generation;
@property(nonatomic) int decision;
@property(nonatomic) int admissionError;
@property(nonatomic) BOOL reaped;
@property(nonatomic) BOOL exited;
@property(nonatomic) int status;
@property(nonatomic) int waitStatus;
@property(nonatomic, strong) NSData *usage;
@end
@implementation BrokerChild
- (void)dealloc { if (_job) { if (_host) ashell_host_pane_release(_job); else herdr_pane_release(_job); } }
@end

// One domain spans the root and all descendant leases. Records remain owned
// by the existing admission/reap lifecycle, not by the weak PID index.
@interface ProcessDomain : NSObject
@property(nonatomic, strong, readonly) NSMapTable<NSNumber *, BrokerChild *> *processes;
// Terminal ownership is scoped to the initial session, not the Darwin process.
@property(nonatomic) pid_t terminalSession, foregroundGroup;
@property(nonatomic, strong) NSNumber *terminalDevice;
@property(nonatomic, copy) NSArray<NSData *> *terminalStreams;
@property(nonatomic, copy) NSData *commandTerminalInput;
@property(nonatomic) herdr_terminal_state terminalAttributes;
@end
@implementation ProcessDomain
- (instancetype)init {
    if ((self = [super init])) _processes = [NSMapTable strongToWeakObjectsMapTable];
    return self;
}
@end

// The dispatch block owns a detached record until its executor finishes. The
// weak domain index still makes the live orphan visible to group signals.
static void reap_orphan(ProcessDomain *domain, BrokerChild *child) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        int status, raw;
        if (remote_pane_poll_usage(child.job, &status, NULL, NULL, NO, &raw) == 0) {
            reap_orphan(domain, child);
            return;
        }
        @synchronized (domain) {
            child.processAdmitted = NO;
            [domain.processes removeObjectForKey:@(child.pid)];
        }
    });
}

@interface SpawnBroker : NSObject <HerdrSpawnBrokerWire, NSXPCListenerDelegate>
@property(nonatomic, strong) ProcessDomain *processDomain;
@property(nonatomic, strong) BrokerChild *rootProcess;
@property(nonatomic, strong) NSUUID *rootExecRequest;
@property(nonatomic, weak) BrokerChild *process;
@property(nonatomic, copy) void (^terminal)(NSData *, void (^)(NSInteger, NSData *, NSString *));
@property(nonatomic, strong) NSMutableDictionary<NSString *, BrokerChild *> *children;
@property(nonatomic) BOOL retired; // Synchronized with request reservation and executor claim.
@property(nonatomic, weak) NSXPCConnection *leaseConnection;
@property(atomic) pid_t leasePID;
@property(nonatomic, strong) NSUUID *leaseRequest;
@property(nonatomic, copy) NSArray<NSFileHandle *> *readDirectories;
@property(nonatomic, strong) NSFileHandle *namedInputDirectory;
@property(nonatomic, copy) NSDictionary<NSString *, NSString *> *namedInputs;
@property(nonatomic, copy) int (^claimLease)(void);
@property(nonatomic, strong) NSXPCListener *listener;
@property(nonatomic, strong) NSMutableSet<NSXPCConnection *> *attachments;
- (NSXPCListenerEndpoint *)openAttachments;
- (void)closeAttachments;
- (void)retireRegisteredScope;
- (void)adoptChildrenAfterExecutorExit;
- (int)processControl:(int)operation target:(pid_t)target value:(int)value;
@end
@implementation SpawnBroker
- (void)terminal:(NSData *)request reply:(void (^)(NSInteger, NSData *, NSString *))reply { self.terminal(request, reply); }
- (instancetype)init {
    if ((self = [super init])) {
        _children = [NSMutableDictionary new];
        _attachments = [NSMutableSet new];
    }
    return self;
}
- (void)ensureProcessDomain {
    @synchronized (self) {
        if (self.processDomain) return;
        pid_t pid = reserve_broker_pid();
        if (!pid) return;
        ProcessDomain *domain = [ProcessDomain new];
        BrokerChild *root = [BrokerChild new];
        root.pid = root.pgid = root.session = pid;
        domain.terminalSession = domain.foregroundGroup = pid;
        root.fileMask = 022;
        root.processAdmitted = YES;
        [domain.processes setObject:root forKey:@(pid)];
        self.rootProcess = root;
        self.process = root;
        self.processDomain = domain;
    }
}
- (int)processResource:(int)operation subject:(BrokerChild *)subject value:(int)value {
    @synchronized (subject) {
        RemotePane *pane = subject.executor;
        if (!subject.processAdmitted || pane.executorExit || pane.interrupted) return -ESRCH;
        if (operation == HERDR_PROCESS_UMASK && (value < 0 || value > 0777)) return -EINVAL;
        if (operation == HERDR_PROCESS_SETPRIORITY && (value < -20 || value > 20)) return -EINVAL;
        if (operation == HERDR_PROCESS_UMASK && value == subject.fileMask) return value;
        if (operation == HERDR_PROCESS_IGNORE_HUP) {
            if (value == -1) return subject.ignoreHup;
            if (value != 0 && value != 1) return -EINVAL;
            if (value == subject.ignoreHup) return 0;
        }
        __block int result = -EPIPE;
        if (pane) {
            // A logical PID is never a Darwin target. Only the still-bound
            // worker may apply process-wide changes to itself.
            [pane.proxy processResourceV1:pane.request operation:operation value:value reply:^(int code) { result = code; }];
        } else if (operation == HERDR_PROCESS_UMASK || operation == HERDR_PROCESS_IGNORE_HUP) {
            result = 0; // No process-wide mask or disposition changes in the app.
        } else if (operation == HERDR_PROCESS_GETPRIORITY) {
            errno = 0;
            int priority = getpriority(PRIO_PROCESS, 0);
            return errno ? -errno : priority + HERDR_PRIORITY_BIAS;
        } else {
            return -ENOTSUP;
        }
        if (result < 0) return result;
        if (operation == HERDR_PROCESS_UMASK) {
            int previous = subject.fileMask;
            subject.fileMask = value;
            return previous;
        }
        if (operation == HERDR_PROCESS_SETPRIORITY) subject.inheritedPriority = @(value);
        if (operation == HERDR_PROCESS_IGNORE_HUP) subject.ignoreHup = value != 0;
        return result;
    }
}
- (int)processControl:(int)operation target:(pid_t)target value:(int)value {
    [self ensureProcessDomain];
    ProcessDomain *domain = self.processDomain;
    BrokerChild *caller = self.process;
    if (!caller) return -EAGAIN;
    if (operation == HERDR_PROCESS_GETPID) return caller.pid;
    if (operation == HERDR_PROCESS_SPAWN_SIGNAL_STATE) {
        if (target < 0 || target >= 8 || value) return -EINVAL;
        if (!caller.wasiSpawnSetup) return -ENOTSUP;
        herdr_wasi_spawn_setup setup;
        [caller.wasiSpawnSetup getBytes:&setup length:sizeof(setup)];
        uint64_t bits = target < 4 ? setup.signal_mask : setup.ignored_signals;
        return (bits >> (16 * (target % 4))) & UINT16_MAX;
    }
    if (operation == HERDR_PROCESS_TTY_GETPGRP || operation == HERDR_PROCESS_TTY_SETPGRP) {
        @synchronized (domain) {
            if (!caller.processAdmitted || caller.session != domain.terminalSession) return -ENOTTY;
            if (domain.terminalStreams) return -ENOTTY;
            NSNumber *device = @((uint32_t)target);
            if (domain.terminalDevice && ![domain.terminalDevice isEqual:device]) return -ENOTTY;
            if (operation == HERDR_PROCESS_TTY_GETPGRP) {
                if (value) return -EINVAL;
                domain.terminalDevice = device;
                return domain.foregroundGroup;
            }
            if (value <= 0) return -EINVAL;
            for (BrokerChild *member in domain.processes.objectEnumerator) {
                if (member.processAdmitted && member.pgid == value && member.session == caller.session) {
                    domain.terminalDevice = device;
                    domain.foregroundGroup = value;
                    return 0;
                }
            }
            return -EPERM;
        }
    }
    if (operation != HERDR_PROCESS_SIGNAL && target < 0) return -EINVAL;
    if (operation == HERDR_PROCESS_SIGNAL && (value < 0 || value >= NSIG)) return -EINVAL;
    if (operation >= HERDR_PROCESS_UMASK && operation <= HERDR_PROCESS_IGNORE_HUP) {
        if ((operation == HERDR_PROCESS_UMASK || operation == HERDR_PROCESS_IGNORE_HUP) && target) return -EINVAL;
        BrokerChild *subject = caller;
        if (target) @synchronized (domain) { subject = [domain.processes objectForKey:@(target)]; }
        return subject ? [self processResource:operation subject:subject value:value] : -ESRCH;
    }
    if (operation == HERDR_PROCESS_WAIT_JOB_EVENT) {
        // Bit 2 observes readiness for SIGCHLD without consuming a wait event.
        if (target <= 0 || !(value & 12) || (value & ~14)) return -EINVAL;
        RemotePane *pane;
        @synchronized (domain) {
            BrokerChild *child = [domain.processes objectForKey:@(target)];
            if (!child.processAdmitted || child.parentPID != caller.pid) return -ECHILD;
            pane = child.executor;
        }
        if (!pane) return 0;
        @synchronized (pane) {
            int error = observe_job_state(pane);
            if (error && error != ESRCH) return -error;
            if ((value & 4) && pane.stoppedPending) {
                int status = pane.stoppedPending;
                if (!(value & 2)) pane.stoppedPending = 0;
                return status;
            }
            if ((value & 8) && pane.continuedPending) {
                if (!(value & 2)) pane.continuedPending = NO;
                return W_STOPCODE(SIGCONT);
            }
        }
        return 0;
    }
    NSMutableArray<RemotePane *> *targets = [NSMutableArray new];
    BOOL selfSignal = NO;
    @synchronized (domain) {
        if (operation == HERDR_PROCESS_GETPPID) return caller.parentPID;
        BrokerChild *subject = target ? [domain.processes objectForKey:@(target)] : caller;
        if (operation != HERDR_PROCESS_SIGNAL && !subject.processAdmitted) return -ESRCH;
        switch (operation) {
            case HERDR_PROCESS_GETPGID: return subject.pgid;
            case HERDR_PROCESS_GETSID: return subject.session;
            case HERDR_PROCESS_SETPGID: {
                if (value < 0) return -EINVAL;
                if (subject != caller && subject.parentPID != caller.pid) return -ESRCH;
                if (subject.session != caller.session || subject.session == subject.pid) return -EPERM;
                pid_t group = value ?: subject.pid;
                if (group != subject.pid) {
                    BOOL found = NO;
                    for (BrokerChild *member in domain.processes.objectEnumerator) {
                        if (member.processAdmitted && member.pgid == group && member.session == subject.session) { found = YES; break; }
                    }
                    if (!found) return -EPERM;
                }
                subject.pgid = group;
                return 0;
            }
            case HERDR_PROCESS_SETSID:
                for (BrokerChild *member in domain.processes.objectEnumerator)
                    if (member.processAdmitted && member.pgid == caller.pid) return -EPERM;
                caller.pgid = caller.session = caller.pid;
                return caller.session;
            case HERDR_PROCESS_SIGNAL:
                if (target == INT32_MIN || target == -1) return -EINVAL;
                for (BrokerChild *member in domain.processes.objectEnumerator) {
                    if (!member.processAdmitted || (target > 0 ? member.pid != target : member.pgid != (target ? -target : caller.pgid))) continue;
                    RemotePane *pane = member.executor;
                    if (pane && !pane.executorExit && !pane.interrupted) [targets addObject:pane];
                    else if (member == caller && !pane) selfSignal = YES;
                }
                break;
            default: return -EINVAL;
        }
    }
    // Do not hold the membership lock while messaging a worker. The executor
    // checks its generation again; a retired XPC lease cannot signal a reuse.
    int failure = selfSignal ? (value ? ENOTSUP : 0) : ESRCH;
    for (RemotePane *pane in targets) {
        __block int error = ESRCH;
        BOOL virtualStop;
        @synchronized (domain) {
            // A dedicated extension can be in an orphaned kernel process
            // group, where Darwin discards default TSTP. The broker owns the
            // WASI stream terminal's default action, not native PTY signals.
            virtualStop = value == SIGTSTP && domain.terminalStreams && pane.wasPreparedAsWASI;
        }
        @synchronized (pane) {
            BOOL useWorker = YES;
            if (value == 0 && (pane.kernelStopped || pane.kernelStopRequested)) {
                // Shells probe the still-live process group after wait reports
                // a stop. A stopped worker cannot answer synchronous XPC.
                error = observe_job_state(pane);
                useWorker = NO;
            } else if (value == SIGSTOP || value == SIGCONT || virtualStop ||
                       (value == SIGKILL && (!pane.brokerJobControl || pane.kernelStopped))) {
                // A stopped extension cannot answer XPC. Use only the PID
                // authenticated by the lease and registered with the exit watch.
                error = observe_job_state(pane);
                if (!error) {
                    const int nativeSignal = virtualStop ? SIGSTOP : value;
                    if (kill(pane.kernelPID, nativeSignal)) error = errno;
                    else if (nativeSignal == SIGSTOP) {
                        pane.kernelStopRequested = YES;
                        if (!pane.kernelStopped) {
                            if (pane.brokerJobControl) {
                                pane.kernelStopped = YES;
                                pane.stoppedPending = W_STOPCODE(virtualStop ? SIGTSTP : SIGSTOP);
                            } else if (virtualStop) pane.logicalStopSignal = SIGTSTP;
                        }
                    } else if (nativeSignal == SIGCONT) {
                        pane.kernelStopRequested = NO;
                        if (pane.brokerJobControl && pane.kernelStopped) {
                            pane.kernelStopped = NO;
                            pane.continuedPending = YES;
                        }
                        if (!pane.kernelStopped) pane.logicalStopSignal = 0;
                    } else if (nativeSignal == SIGKILL) pane.acknowledgedSignal = SIGKILL;
                }
                // Keep the existing lease's self-kill route if the sandbox
                // refuses a host syscall and the worker can still answer XPC.
                useWorker = value == SIGKILL && error && !pane.kernelStopped && !pane.kernelStopRequested &&
                    !pane.executorExit && !pane.cancelled && !pane.interrupted;
            }
            if (useWorker) {
                [pane.proxy signalPaneV1:pane.request signal:value reply:^(int result) { error = result; }];
                // Probes and default stop/ignore signals must not replace a death fallback.
                if (!error && value && value != SIGSTOP && value != SIGCONT && value != SIGTSTP &&
                    value != SIGTTIN && value != SIGTTOU && value != SIGCHLD && value != SIGURG &&
                    value != SIGWINCH && value != SIGINFO) pane.acknowledgedSignal = value;
            }
        }
        if (!error) failure = 0;
        else if (failure == ESRCH) failure = error;
    }
    return -failure;
}
- (BOOL)ownsCurrentLeaseConnection {
    NSXPCConnection *connection = NSXPCConnection.currentConnection;
    @synchronized (self) {
        return !self.retired && connection && connection.processIdentifier == self.leasePID &&
            (connection == self.leaseConnection || [self.attachments containsObject:connection]);
    }
}
- (void)processControlV1:(int)operation target:(pid_t)target value:(int)value reply:(void (^)(int))reply {
    reply([self ownsCurrentLeaseConnection] ? [self processControl:operation target:target value:value] : -ESRCH);
}
- (void)openReadOnlyFileV1:(NSFileHandle *)directory path:(NSString *)path follow:(BOOL)follow reply:(void (^)(int, NSFileHandle *))reply {
    if (![self ownsCurrentLeaseConnection]) { reply(ESRCH, nil); return; }
    if (!path.length || path.isAbsolutePath || [path.pathComponents containsObject:@".."]) { reply(EINVAL, nil); return; }
    int error = herdr_check_process_vector(@[path], NO);
    const char *name = path.fileSystemRepresentation;
    if (error || !name || strlen(name) >= PATH_MAX) { reply(error ?: ENAMETOOLONG, nil); return; }
    struct stat requested;
    error = herdr_directory_identity(directory, &requested);
    if (error) { reply(error, nil); return; }
    struct stat filesystemRoot;
    if (stat("/", &filesystemRoot)) { reply(EPERM, nil); return; }
    NSFileHandle *base = nil;
    NSString *operand = path;
    if (requested.st_dev == filesystemRoot.st_dev && requested.st_ino == filesystemRoot.st_ino) {
        // The default '/' preopen is sandboxed in the worker. Only exact
        // invocation operands, never that entire tree, can use this fallback.
        operand = self.namedInputs[path];
        base = operand ? self.namedInputDirectory : nil;
    } else {
        for (NSFileHandle *root in self.readDirectories) {
            struct stat granted;
            if (!herdr_directory_identity(root, &granted) && requested.st_dev == granted.st_dev && requested.st_ino == granted.st_ino) {
                base = root;
                break;
            }
        }
    }
    if (!base) { reply(EPERM, nil); return; }
    int fd = openat(base.fileDescriptor, operand.fileSystemRepresentation,
                    O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_RESOLVE_BENEATH | (follow ? 0 : O_NOFOLLOW_ANY));
    if (fd < 0) { reply(errno == ENOTCAPABLE ? EPERM : errno, nil); return; }
    error = herdr_check_process_executable(fd);
    if (error) { close(fd); reply(error, nil); return; }
    reply(0, [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES]);
}
- (void)configureNamedInputs:(NSArray<NSString *> *)argv {
    NSURL *documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    if (!documents) return;
    int fd = open(documents.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return;
    NSFileHandle *directory = [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
    char actualPath[PATH_MAX];
    if (fcntl(fd, F_GETPATH, actualPath) == -1) return;
    NSString *root = [[NSFileManager.defaultManager stringWithFileSystemRepresentation:actualPath length:strlen(actualPath)] stringByAppendingString:@"/"];
    NSString *alias = [documents.path stringByAppendingString:@"/"];
    NSMutableDictionary<NSString *, NSString *> *inputs = [NSMutableDictionary new];
    for (NSString *argument in argv) {
        if (!argument.isAbsolutePath || [argument.pathComponents containsObject:@".."]) continue;
        NSString *prefix = [argument hasPrefix:root] ? root : ([argument hasPrefix:alias] ? alias : nil);
        if (!prefix || argument.length == prefix.length) continue;
        NSString *relative = [argument substringFromIndex:prefix.length];
        if (!relative.length || relative.isAbsolutePath || relative.length >= PATH_MAX) continue;
        inputs[[argument substringFromIndex:1]] = relative;
    }
    if (inputs.count) {
        self.namedInputDirectory = directory;
        self.namedInputs = inputs;
    }
}
- (void)commandTerminalV1:(NSFileHandle *)input attach:(BOOL)attach reply:(void (^)(int))reply {
    NSXPCConnection *connection = NSXPCConnection.currentConnection;
    ProcessDomain *domain = self.processDomain;
    if (!connection || connection != self.leaseConnection || connection.processIdentifier != self.leasePID ||
        self.process != self.rootProcess || !domain) { reply(ESRCH); return; }
    NSData *identity = terminal_stream_identity(input.fileDescriptor);
    if (!identity) { reply(ENOTTY); return; }
    int error = 0;
    @synchronized (domain) {
        if (!domain.terminalStreams || !self.process.processAdmitted) error = ENOTTY;
        else if (attach && domain.commandTerminalInput) error = EBUSY;
        else if (!attach && ![domain.commandTerminalInput isEqual:identity]) error = ESRCH;
        else domain.commandTerminalInput = attach ? identity : nil;
    }
    reply(error);
}
- (void)streamTerminalV1:(NSFileHandle *)file operation:(int)operation value:(int)value
                    input:(NSData *)input reply:(void (^)(int, NSData *))reply {
    NSXPCConnection *connection = NSXPCConnection.currentConnection;
    BOOL authorized;
    @synchronized (self) {
        authorized = connection && connection.processIdentifier == self.leasePID &&
            (connection == self.leaseConnection || [self.attachments containsObject:connection]);
    }
    if (!authorized) { reply(-ESRCH, [NSData data]); return; }
    if (operation == HERDR_TTY_SETATTR && input.length != sizeof(herdr_terminal_state)) {
        reply(-EINVAL, [NSData data]); return;
    }
    herdr_terminal_state attrs = {0};
    if (operation == HERDR_TTY_SETATTR) [input getBytes:&attrs length:sizeof(attrs)];
    int result = herdr_host_stream_terminal((__bridge void *)self, file.fileDescriptor, operation, value, &attrs);
    reply(result, result == 0 && operation == HERDR_TTY_GETATTR
        ? [NSData dataWithBytes:&attrs length:sizeof(attrs)] : [NSData data]);
}
- (void)openNullDeviceV1:(int)access reply:(void (^)(int, NSFileHandle *))reply {
    NSXPCConnection *connection = NSXPCConnection.currentConnection;
    BOOL authorized;
    @synchronized (self) {
        authorized = connection && connection.processIdentifier == self.leasePID &&
            (connection == self.leaseConnection || [self.attachments containsObject:connection]);
    }
    if (!authorized) { reply(ESRCH, nil); return; }
    if (access != O_RDONLY && access != O_WRONLY && access != O_RDWR) { reply(EINVAL, nil); return; }
    int fd = open("/dev/null", access | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) { reply(errno, nil); return; }
    reply(0, [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES]);
}
- (NSXPCListenerEndpoint *)openAttachments {
    NSXPCListener *listener = NSXPCListener.anonymousListener;
    listener.delegate = self;
    @synchronized (self) {
        if (self.listener || self.leasePID <= 0) return nil;
        self.listener = listener;
        [listener resume];
        return listener.endpoint;
    }
}
- (void)closeAttachments {
    NSXPCListener *listener;
    NSArray<NSXPCConnection *> *connections;
    @synchronized (self) {
        listener = self.listener;
        self.listener = nil;
        connections = self.attachments.allObjects;
        [self.attachments removeAllObjects];
    }
    [listener invalidate];
    for (NSXPCConnection *connection in connections) [connection invalidate];
}
- (void)retireRegisteredScope {
    NSMutableDictionary<NSString *, BrokerChild *> *retired;
    @synchronized (self) {
        if (self.retired) return;
        self.retired = YES;
        retired = self.children;
        for (BrokerChild *child in retired.objectEnumerator) child.processAdmitted = NO;
        self.children = [NSMutableDictionary new];
    }
    // Releasing a worker sends synchronous XPC. Drop the detached records
    // off the UI thread and never while holding the admission lock.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ [retired removeAllObjects]; });
}
- (void)adoptChildrenAfterExecutorExit {
    ProcessDomain *domain = self.processDomain;
    NSMutableArray<BrokerChild *> *adopted = [NSMutableArray new];
    @synchronized (self) {
        if (self.retired) return;
        @synchronized (domain) {
            for (NSString *token in self.children.allKeys) {
                BrokerChild *child = self.children[token];
                if (child.decision != HerdrChildCommitted || child.reaped || !child.processAdmitted) continue;
                child.parentPID = 1; // Adopted by the domain reaper, not another guest.
                [adopted addObject:child];
                [self.children removeObjectForKey:token];
            }
        }
        [self retireRegisteredScope]; // Revoke unclaimed requests and stale receipts.
    }
    for (BrokerChild *child in adopted) reap_orphan(domain, child);
}
- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)connection {
    // The endpoint is delivered over the verified primary channel. It is scoped
    // to this lease and accepts only the same observed executor process.
    @synchronized (self) {
        if (listener != self.listener || connection.processIdentifier != self.leasePID) return NO;
        [self.attachments addObject:connection];
        connection.exportedInterface = herdr_spawn_broker_wire_interface();
        connection.exportedObject = self;
        __weak SpawnBroker *owner = self;
        __weak NSXPCConnection *attached = connection;
        connection.invalidationHandler = ^{
            SpawnBroker *scope = owner;
            NSXPCConnection *closed = attached;
            if (scope && closed) @synchronized (scope) { [scope.attachments removeObject:closed]; }
        };
        [connection resume];
    }
    return YES;
}
- (void)spawnChild:(NSString *)command cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate reply:(void (^)(int, NSString *, NSFileHandle *, NSFileHandle *))reply {
    [self spawn:command cwd:cwd env:env cols:cols rows:rows tty:tty separateStderr:separate host:NO reply:reply];
}
- (void)spawnHostChild:(NSString *)command cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate reply:(void (^)(int, NSString *, NSFileHandle *, NSFileHandle *))reply {
    [self spawn:command cwd:cwd env:env cols:cols rows:rows tty:tty separateStderr:separate host:YES reply:reply];
}
- (void)spawn:(NSString *)command cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate host:(BOOL)host reply:(void (^)(int, NSString *, NSFileHandle *, NSFileHandle *))reply {
    const char **values = calloc(env.count + 2, sizeof(*values));
    if (!values) { reply(ENOMEM, nil, nil, nil); return; }
    NSUInteger count = 0;
    for (NSString *value in env) {
        if (host && ([value hasPrefix:@"HERDR_WORKER_PID="] || [value hasPrefix:@"ASHELL_WORKER_PID="] || [value hasPrefix:@"ASHELL_WORKER_ROOT_PID="] || [value hasPrefix:@"TMPDIR="])) continue;
        values[count++] = value.UTF8String;
    }
    NSString *temporary = host ? [@"TMPDIR=" stringByAppendingString:NSTemporaryDirectory()] : nil;
    if (temporary) values[count++] = temporary.UTF8String;
    int fd = -1;
    BrokerChild *child = [BrokerChild new];
    child.host = host;
    herdr_pane_options options = { .size = sizeof(options), .tty = tty, .separate_stderr = separate };
    void *job = NULL;
    int error = (host ? ashell_host_pane_spawn_ex : herdr_pane_spawn_ex)(command.UTF8String, cwd.fileSystemRepresentation, cols, rows, values, &options, &fd, &job);
    free(values);
    if (error) { reply(error, nil, nil, nil); return; }
    child.job = job;
    NSString *token = NSUUID.UUID.UUIDString;
    @synchronized (self) { self.children[token] = child; }
    NSFileHandle *output = [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
    NSFileHandle *errors = options.stderr_fd >= 0 ? [[NSFileHandle alloc] initWithFileDescriptor:options.stderr_fd closeOnDealloc:YES] : nil;
    reply(0, token, output, errors);
}
- (void)prepareChildV1:(NSUUID *)request command:(NSString *)command cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply {
    [self prepareChild:request command:command argv:nil cwd:cwd directory:nil env:env handles:nil slots:nil executable:nil continuation:nil setup:nil nativeSetup:nil replaceRoot:NO cols:cols rows:rows tty:tty separateStderr:separate reply:reply];
}
- (void)prepareRegisteredChildV2:(NSUUID *)request image:(NSString *)image argv:(NSArray<NSString *> *)argv cwd:(NSFileHandle *)cwd env:(NSArray<NSString *> *)env handles:(NSArray<NSFileHandle *> *)handles slots:(NSData *)slots executable:(NSFileHandle *)executable continuation:(NSFileHandle * _Nullable)continuation reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply {
    [self prepareRegisteredChild:request image:image argv:argv cwd:cwd env:env handles:handles slots:slots executable:executable continuation:continuation setup:nil nativeSetup:nil replaceRoot:NO reply:reply];
}
- (void)prepareWASIChildV1:(NSUUID *)request image:(NSString *)image argv:(NSArray<NSString *> *)argv cwd:(NSFileHandle *)cwd env:(NSArray<NSString *> *)env handles:(NSArray<NSFileHandle *> *)handles slots:(NSData *)slots executable:(NSFileHandle *)executable setup:(NSData *)setup reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply {
    if (setup.length != sizeof(herdr_wasi_spawn_setup) || !executable ||
        (![image isEqualToString:@"wasmkit"] && ![image isEqualToString:@"wasm-jsc"])) {
        reply(EINVAL, nil, nil);
        return;
    }
    herdr_wasi_spawn_setup state;
    [setup getBytes:&state length:sizeof(state)];
    if (state.group_mode < 0 || state.group_mode > 2 || state.pgid < 0 || (state.group_mode != 1 && state.pgid)) {
        reply(EINVAL, nil, nil);
        return;
    }
    [self prepareRegisteredChild:request image:image argv:argv cwd:cwd env:env handles:handles slots:slots executable:executable continuation:nil setup:setup nativeSetup:nil replaceRoot:NO reply:reply];
}
- (void)prepareNativeChildV1:(NSUUID *)request image:(NSString *)image argv:(NSArray<NSString *> *)argv cwd:(NSFileHandle *)cwd env:(NSArray<NSString *> *)env handles:(NSArray<NSFileHandle *> *)handles slots:(NSData *)slots setup:(NSData *)setup reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply {
    if (setup.length != sizeof(ios_worker_spawn_setup) || !image.length || [image containsString:@"/"] ||
        handles.count != 3 || slots.length != 3 * sizeof(herdr_process_slot)) {
        reply(EINVAL, nil, nil);
        return;
    }
    ios_worker_spawn_setup state;
    [setup getBytes:&state length:sizeof(state)];
    if (state.group_mode < IOS_WORKER_INHERIT_GROUP || state.group_mode > IOS_WORKER_SET_SESSION ||
        state.pgid < 0 || (state.group_mode != IOS_WORKER_SET_GROUP && state.pgid)) {
        reply(EINVAL, nil, nil);
        return;
    }
    [self prepareRegisteredChild:request image:image argv:argv cwd:cwd env:env handles:handles slots:slots executable:nil continuation:nil setup:nil nativeSetup:setup replaceRoot:NO reply:reply];
}
- (void)prepareRootExec:(NSUUID *)request image:(NSString *)image argv:(NSArray<NSString *> *)argv cwd:(NSFileHandle *)cwd env:(NSArray<NSString *> *)env handles:(NSArray<NSFileHandle *> *)handles slots:(NSData *)slots reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply {
    // Only the in-app owner of a root scope may move its process to a worker.
    if (NSXPCConnection.currentConnection) { reply(ENOTSUP, nil, nil); return; }
    ios_worker_spawn_setup state = {0};
    sigemptyset(&state.signal_mask);
    sigemptyset(&state.default_signals);
    sigemptyset(&state.ignored_signals);
    [self ensureProcessDomain];
    @synchronized (self.rootProcess) {
        if (self.rootProcess.ignoreHup) sigaddset(&state.ignored_signals, SIGHUP);
    }
    NSData *setup = [NSData dataWithBytes:&state length:sizeof(state)];
    [self prepareRegisteredChild:request image:image argv:argv cwd:cwd env:env handles:handles slots:slots executable:nil continuation:nil setup:nil nativeSetup:setup replaceRoot:YES reply:reply];
}
- (void)prepareRegisteredChild:(NSUUID *)request image:(NSString *)image argv:(NSArray<NSString *> *)argv cwd:(NSFileHandle *)cwd env:(NSArray<NSString *> *)env handles:(NSArray<NSFileHandle *> *)handles slots:(NSData *)slots executable:(NSFileHandle *)executable continuation:(NSFileHandle *)continuation setup:(NSData *)setup nativeSetup:(NSData *)nativeSetup replaceRoot:(BOOL)replaceRoot reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply {
    // External callers cannot submit a checkpoint until its source lease is authenticated.
    if (continuation && NSXPCConnection.currentConnection) { reply(ENOTSUP, nil, nil); return; }
    int error = image.length ? herdr_check_process_vector(@[image], NO) : EINVAL;
    if (!error && continuation && (!executable ||
        (![image isEqualToString:@"wasmkit"] && ![image isEqualToString:@"wasm-jsc"] && ![image isEqualToString:@"wasm-aot"]))) error = EINVAL;
    if (!error) error = herdr_check_process_vector(argv, NO);
    if (!error) error = herdr_check_process_vector(env, YES);
    if (!error) error = herdr_decode_process_descriptors(handles, slots, NULL);
    if (!error && executable) error = herdr_check_process_executable(executable.fileDescriptor);
    struct stat identity;
    if (!error) error = herdr_directory_identity(cwd, &identity);
    char path[PATH_MAX];
    if (!error && fcntl(cwd.fileDescriptor, F_GETPATH, path) == -1) error = errno;
    if (error) { reply(error, nil, nil); return; }
    NSString *pathname = [NSFileManager.defaultManager stringWithFileSystemRepresentation:path length:strlen(path)];
    [self prepareChild:request command:image argv:argv cwd:pathname directory:cwd env:env handles:handles slots:slots executable:executable continuation:continuation setup:setup nativeSetup:nativeSetup replaceRoot:replaceRoot cols:80 rows:24 tty:NO separateStderr:YES reply:reply];
}
- (void)prepareChild:(NSUUID *)request command:(NSString *)command argv:(NSArray<NSString *> *)argv cwd:(NSString *)cwd directory:(NSFileHandle *)directory env:(NSArray<NSString *> *)env handles:(NSArray<NSFileHandle *> *)handles slots:(NSData *)slots executable:(NSFileHandle *)executable continuation:(NSFileHandle *)continuation setup:(NSData *)setup nativeSetup:(NSData *)nativeSetup replaceRoot:(BOOL)replaceRoot cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply {
    if (!request || !command.length || !cwd.isAbsolutePath || !cols || !rows) { reply(EINVAL, nil, nil); return; }
    [self ensureProcessDomain];
    if (!self.process) { reply(EAGAIN, nil, nil); return; }
    NSString *token = request.UUIDString;
    BrokerChild *child = [BrokerChild new];
    child.parked = YES;
    child.admissionError = EINPROGRESS;
    int reservation = 0;
    BrokerChild *parent;
    @synchronized (self) {
        parent = self.process;
        if (self.retired) reservation = ECANCELED;
        else if (replaceRoot && (!parent || parent != self.rootProcess || parent.executor || self.rootExecRequest)) reservation = EBUSY;
        else if (self.children[token]) reservation = EALREADY;
        // Failed receipts also occupy a request slot until released.
        else if (self.children.count >= HERDR_BROKER_REQUEST_LIMIT || !(child.pid = replaceRoot ? parent.pid : reserve_broker_pid())) reservation = EAGAIN;
        else {
            if (replaceRoot) self.rootExecRequest = request;
            child.generation = NSUUID.UUID;
            self.children[token] = child;
        }
    }
    if (reservation) { reply(reservation, nil, nil); return; }
    ProcessDomain *domain = self.processDomain;
    @synchronized (parent) {
        child.fileMask = parent.fileMask;
        child.inheritedPriority = parent.inheritedPriority;
        child.ignoreHup = parent.ignoreHup;
    }
    herdr_wasi_spawn_setup state = {0};
    if (setup) {
        [setup getBytes:&state length:sizeof(state)];
        child.wasiSpawnSetup = setup;
        child.ignoreHup = (state.ignored_signals & 1) != 0; // Guest SIGHUP is signal 1.
    }
    if (nativeSetup) {
        ios_worker_spawn_setup native;
        [nativeSetup getBytes:&native length:sizeof(native)];
        child.nativeSpawnSetup = nativeSetup;
        child.ignoreHup = sigismember(&native.ignored_signals, SIGHUP) == 1 &&
            sigismember(&native.default_signals, SIGHUP) != 1;
        state.group_mode = native.group_mode;
        state.pgid = native.pgid;
    }
    int error = 0;
    @synchronized (domain) {
        child.parentPID = replaceRoot ? parent.parentPID : parent.pid;
        child.pgid = parent.pgid;
        child.session = parent.session;
        if (state.group_mode == 2) child.pgid = child.session = child.pid;
        else if (state.group_mode == 1) {
            child.pgid = state.pgid ?: child.pid;
            if (child.pgid != child.pid) {
                error = EPERM;
                for (BrokerChild *member in domain.processes.objectEnumerator) {
                    if (member.processAdmitted && member.pgid == child.pgid && member.session == child.session) {
                        error = 0;
                        break;
                    }
                }
            }
        }
        if (!error && !replaceRoot) [domain.processes setObject:child forKey:@(child.pid)];
    }

    const char **values = error ? NULL : calloc(env.count + 1, sizeof(*values));
    if (!error && !values) error = ENOMEM;
    int fd = -1;
    void *job = NULL;
    herdr_pane_options options = { .size = sizeof(options), .tty = tty, .separate_stderr = separate };
    if (values) {
        for (NSUInteger i = 0; i < env.count; i++) values[i] = env[i].UTF8String;
        __weak SpawnBroker *owner = self;
        __block __weak SpawnBroker *replacementLease;
        __weak BrokerChild *pending = child;
        NSUUID *generation = child.generation;
        error = remote_pane_prepare(command.UTF8String, cwd.fileSystemRepresentation, cols, rows, values, &options, &fd, &job, child.pid, generation, argv, directory, handles, slots, executable, continuation, replaceRoot, ^int {
            SpawnBroker *broker = owner;
            BrokerChild *record = pending;
            if (!broker || !record) return ESRCH;
            @synchronized (broker) {
                if (broker.children[token] != record || record.generation != generation || !record.dispatchRequested) return ESRCH;
                // This is the broker's decision, not a worker's transport ack.
                @synchronized (domain) {
                    if (replaceRoot) {
                        SpawnBroker *lease = replacementLease;
                        if (!lease || broker.process != parent || broker.rootExecRequest != request) return ESRCH;
                        // The new image must still wait for children created by
                        // the old image. Keep only the root receipt on the host.
                        @synchronized (lease) {
                            for (NSString *key in broker.children.allKeys) {
                                if ([key isEqualToString:token]) continue;
                                lease.children[key] = broker.children[key];
                                [broker.children removeObjectForKey:key];
                            }
                        }
                        parent.processAdmitted = NO;
                        broker.rootProcess = record;
                        broker.process = record;
                        [domain.processes setObject:record forKey:@(record.pid)];
                    }
                    record.processAdmitted = YES;
                }
                record.decision = HerdrChildCommitted;
                record.admissionError = 0;
                return 0;
            }
        }, ^(SpawnBroker *lease) {
            if (replaceRoot) replacementLease = lease;
            lease.processDomain = domain;
            lease.process = child;
            if (directory) {
                NSMutableArray<NSFileHandle *> *roots = [NSMutableArray arrayWithObject:directory];
                if (slots.length > handles.count * sizeof(herdr_process_slot)) {
                    // The complete metadata validator already rejected any
                    // directory handle without a matching directory record.
                    for (NSFileHandle *handle in handles) {
                        struct stat identity;
                        if (!herdr_directory_identity(handle, &identity)) [roots addObject:handle];
                    }
                }
                lease.readDirectories = roots;
                [lease configureNamedInputs:argv];
            }
        });
        free(values);
    }
    if (!error && executable && job && !nativeSetup) {
        RemotePane *pane = (__bridge RemotePane *)job;
        pane.wasPreparedAsWASI = YES;
    }
    // Pin the result in child before publishing the receipt. A concurrent release
    // may remove the dictionary entry, but it cannot race resource destruction.
    NSFileHandle *output = error ? nil : [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
    NSFileHandle *errors = !error && options.stderr_fd >= 0 ? [[NSFileHandle alloc] initWithFileDescriptor:options.stderr_fd closeOnDealloc:YES] : nil;
    @synchronized (self) {
        child.job = job;
        child.executor = (__bridge RemotePane *)job;
        if (self.children[token] != child) error = ECANCELED;
        child.admissionError = error;
        if (!error) child.decision = HerdrChildPrepared;
    }
    reply(error, error ? nil : output, error ? nil : errors);
}
- (void)childAdmissionV1:(NSUUID *)request reply:(void (^)(int, int, pid_t))reply {
    int error = ESRCH, decision = 0;
    pid_t pid = 0;
    if (request) @synchronized (self) {
        BrokerChild *child = self.children[request.UUIDString];
        if (child.parked) {
            error = child.admissionError;
            decision = child.decision;
            if (!error && decision == HerdrChildCommitted) pid = child.pid;
        }
    }
    reply(error, decision, pid);
}
- (void)claimPaneCommitV1:(NSUUID *)request reply:(void (^)(int))reply {
    NSXPCConnection *incoming = NSXPCConnection.currentConnection;
    int (^claim)(void) = self.claimLease;
    pid_t pid = self.leasePID;
    if (!incoming || incoming != self.leaseConnection || pid <= 0 || incoming.processIdentifier != pid ||
        ![self.leaseRequest isEqual:request] || !claim) { reply(ESRCH); return; }
    reply(claim());
}
- (void)commitChildV1:(NSUUID *)request reply:(void (^)(int))reply {
    if (!request) { reply(EINVAL); return; }
    BrokerChild *child;
    int error = ESRCH;
    BOOL dispatch = NO;
    @synchronized (self) {
        child = self.children[request.UUIDString];
        if (child.parked) {
            error = child.admissionError;
            dispatch = !error && child.decision == HerdrChildPrepared;
            if (dispatch) {
                child.decision = 0;
                child.admissionError = EINPROGRESS;
                child.dispatchRequested = YES;
            }
        }
    }
    if (dispatch) {
        BOOL acknowledged = NO;
        error = remote_pane_commit((__bridge RemotePane *)child.job, YES, &acknowledged);
        void *abandoned = NULL;
        @synchronized (self) {
            // The claim and revocation race under the same lock. Without a claim
            // the guest cannot have run, and a late claim must no longer succeed.
            if (child.decision == HerdrChildCommitted) error = 0;
            else {
                child.dispatchRequested = NO;
                if (!acknowledged || !error) error = EPIPE;
                abandoned = child.job;
                child.job = NULL;
            }
            child.admissionError = error;
        }
        if (abandoned) herdr_pane_release(abandoned);
    }
    reply(error);
}
- (BrokerChild *)child:(NSString *)token {
    @synchronized (self) {
        BrokerChild *child = self.children[token];
        return (!child.parked || (child.decision == HerdrChildCommitted && !child.reaped)) ? child : nil;
    }
}
- (void)waitChild:(BrokerChild *)child token:(NSString *)token consume:(BOOL)consume reply:(void (^)(int, int, NSData *))reply {
    int status = 0, waitStatus = 0, available = 0, result = -ECHILD;
    struct rusage usage;
    NSData *usageData = nil;
    RemotePane *executor;
    NSUUID *generation;
    @synchronized (self) {
        if (self.children[token] == child && !child.reaped) {
            generation = child.generation;
            if (!child.exited) executor = (__bridge RemotePane *)child.job;
        }
    }
    if (executor) {
        result = remote_pane_poll_usage((__bridge void *)executor, &status, &usage, &available, NO, &waitStatus);
        if (result == 1 && available) usageData = [NSData dataWithBytes:&usage length:sizeof(usage)];
    }
    @synchronized (self) {
        if (self.children[token] != child || child.reaped) result = -ECHILD;
        else if (child.generation != generation) result = -EAGAIN;
        else {
            // Preserve the first observed terminal status past connection loss.
            if (result == 1 && !child.exited) {
                child.exited = YES;
                child.status = status;
                child.waitStatus = waitStatus;
                child.usage = usageData;
            }
            if (child.exited) {
                result = 1;
                status = consume ? child.waitStatus : child.status;
                usageData = child.usage;
                child.reaped = consume;
                if (consume) child.processAdmitted = NO;
            }
        }
    }
    reply(result, result == 1 ? status : 0, result == 1 ? usageData : nil);
}
- (void)reapPidV1:(pid_t)pid reply:(void (^)(int, int))reply {
    [self reapPidUsageV1:pid reply:^(int result, int status, NSData *usage) { reply(result, status); }];
}
- (void)reapPidUsageV1:(pid_t)pid reply:(void (^)(int, int, NSData *))reply {
    NSString *token;
    BrokerChild *child;
    if (pid > 0) @synchronized (self) {
        for (NSString *key in self.children) {
            BrokerChild *candidate = self.children[key];
            if (candidate.pid == pid && candidate.decision == HerdrChildCommitted && !candidate.reaped) {
                child = candidate;
                token = key;
                break;
            }
        }
    }
    if (!child) { reply(-ECHILD, 0, nil); return; }
    [self waitChild:child token:token consume:YES reply:reply];
}
- (void)pollChild:(NSString *)token reply:(void (^)(int, int))reply {
    [self pollChildUsage:token reply:^(int result, int status, NSData *usage) { reply(result, status); }];
}
- (void)pollChildUsage:(NSString *)token reply:(void (^)(int, int, NSData *))reply {
    BrokerChild *child = [self child:token];
    if (child.parked) { [self waitChild:child token:token consume:NO reply:reply]; return; }
    int status = 0;
    int available = 0;
    struct rusage usage;
    int result = child ? (child.host ? ashell_host_pane_poll_usage : herdr_pane_poll_usage)(child.job, &status, &usage, &available) : -ESRCH;
    reply(result, status, result == 1 && available ? [NSData dataWithBytes:&usage length:sizeof(usage)] : nil);
}
- (void)closeChildInput:(NSString *)token reply:(void (^)(int))reply {
    BrokerChild *child = [self child:token];
    reply(child ? (child.host ? ashell_host_pane_close_stdin : herdr_pane_close_stdin)(child.job) : ESRCH);
}
- (void)cancelChild:(NSString *)token reply:(void (^)(int))reply {
    BrokerChild *child = [self child:token];
    reply(child ? (child.host ? ashell_host_pane_cancel : herdr_pane_cancel)(child.job) : ESRCH);
}
- (void)resizeChild:(NSString *)token cols:(unsigned)cols rows:(unsigned)rows reply:(void (^)(int))reply {
    BrokerChild *child = [self child:token];
    reply(child ? (child.host ? ashell_host_pane_resize : herdr_pane_resize)(child.job, cols, rows) : ESRCH);
}
- (void)interruptChild:(NSString *)token reply:(void (^)(int))reply {
    BrokerChild *child = [self child:token];
    reply(child ? (child.host ? ashell_host_pane_interrupt : herdr_pane_interrupt)(child.job) : ESRCH);
}
- (void)releaseChild:(NSString *)token {
    // Deallocation may invoke XPC. Pin the child until after leaving the lock.
    __attribute__((objc_precise_lifetime)) BrokerChild *released;
    @synchronized (self) {
        released = self.children[token];
        if ([self.rootExecRequest.UUIDString isEqualToString:token]) self.rootExecRequest = nil;
        released.processAdmitted = NO;
        [self.children removeObjectForKey:token];
    }
    (void)released;
}
@end



int herdr_pane_spawn(const char *command, const char *cwd, unsigned cols, unsigned rows, const char *const *envp, int *fd_out, void **job_out) {
    herdr_pane_options options = {.size = sizeof(options), .tty = 1};
    return herdr_pane_spawn_ex(command, cwd, cols, rows, envp, &options, fd_out, job_out);
}
int herdr_pane_spawn_ex(const char *command, const char *cwd, unsigned cols, unsigned rows, const char *const *envp, herdr_pane_options *options, int *fd_out, void **job_out) {
    int error = remote_pane_prepare(command, cwd, cols, rows, envp, options, fd_out, job_out, 0, nil, nil, nil, nil, nil, nil, nil, NO, nil, nil);
    if (error) return error;
    BOOL acknowledged;
    error = remote_pane_commit((__bridge RemotePane *)*job_out, NO, &acknowledged);
    if (error) {
        close(*fd_out);
        if (options->stderr_fd >= 0) close(options->stderr_fd);
        herdr_pane_release(*job_out);
        *job_out = NULL;
        *fd_out = options->stderr_fd = -1;
    }
    return error;
}

static int remote_pane_prepare(const char *command, const char *cwd, unsigned cols, unsigned rows, const char *const *envp, herdr_pane_options *options, int *fd_out, void **job_out, pid_t logicalPID, NSUUID *generation, NSArray<NSString *> *argv, NSFileHandle *directory, NSArray<NSFileHandle *> *handles, NSData *slots, NSFileHandle *executable, NSFileHandle *continuation, BOOL quietPrepare, int (^claim)(void), void (^configureLease)(SpawnBroker *)) {
    if (fd_out) *fd_out = -1;
    if (job_out) *job_out = NULL;
    if (!options || options->size < sizeof(*options)) return EINVAL;
    options->stderr_fd = -1;
    if (!command || !cwd || !fd_out || !job_out || !cols || !rows) return EINVAL;
    if (NSThread.isMainThread) return EDEADLK;
    @autoreleasepool {
        NSString *home = NSHomeDirectory();
        if (!argv) for (size_t i = 0; envp && envp[i]; i++)
            if (!strncmp(envp[i], "HOME=", 5)) home = @(envp[i] + 5);
        RemotePane *pane = [RemotePane new];
        pane.directories = [NSMutableArray array];
        NSURL *homeURL = [NSURL fileURLWithPath:home isDirectory:YES];
        NSURL *documentsURL = [homeURL URLByAppendingPathComponent:@"Documents" isDirectory:YES];
        NSURL *cwdURL = [NSURL fileURLWithPath:@(cwd) isDirectory:YES];
        log_host_library("before_scope_acquire");
        NSString *container = NSHomeDirectory().stringByResolvingSymlinksInPath;
        NSString *containerPrefix = [container stringByAppendingString:@"/"];
        for (NSURL *url in argv ? @[cwdURL] : @[homeURL, documentsURL, cwdURL]) {
            NSString *path = url.path.stringByResolvingSymlinksInPath;
            // The host's own container needs no dynamic grant. Only external
            // bookmarked folders belong to this pane's scope lifetime.
            BOOL owned = [path isEqualToString:container] || [path hasPrefix:containerPrefix];
            BOOL acquired = !owned && [url startAccessingSecurityScopedResource];
            if (acquired) [pane.directories addObject:url];
            NSLog(@"Herdr host directory scope: phase=acquire url=%@ own_container=%d acquired=%d", path, owned, acquired);
        }
        log_host_library("after_scope_acquire");
        NSError *bookmarkFailure = nil;
        // Default bookmarks carry Foundation's implicit ephemeral sandbox scope.
        // A pathname alone grants no access to the containing app's private files.
        NSData *cwdBookmark = [cwdURL
            bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:&bookmarkFailure];
        NSData *homeBookmark = cwdBookmark && !argv ? [homeURL
            bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:&bookmarkFailure] : nil;
        NSData *documentsBookmark = homeBookmark ? [documentsURL
            bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:&bookmarkFailure] : nil;
        if (!cwdBookmark || (!argv && (!homeBookmark || !documentsBookmark))) {
            NSLog(@"Herdr pane directory bookmark failed: %@", bookmarkFailure);
            if (!quietPrepare && thread_stderr) fprintf(thread_stderr, "herdr worker bookmark failed: %s %ld: %s\n", bookmarkFailure.domain.UTF8String, (long)bookmarkFailure.code, bookmarkFailure.localizedDescription.UTF8String);
            return [bookmarkFailure.domain isEqualToString:NSPOSIXErrorDomain] ? (int)bookmarkFailure.code : EIO;
        }
        if (!argv) {
            // A real create/read/unlink in this host-owned disposable directory proves
            // the worker capability; bookmark resolution or access(W_OK) alone does not.
            NSString *template = [documentsURL.path stringByAppendingPathComponent:@".herdr-pane-access.XXXXXX"];
            char *probe = strdup(template.fileSystemRepresentation);
            if (!probe) return ENOMEM;
            if (!mkdtemp(probe)) { int code = errno; if (thread_stderr) fprintf(thread_stderr, "herdr worker probe %s: %s\n", probe, strerror(code)); free(probe); return code; }
            pane.probeDirectory = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:probe length:strlen(probe)];
            free(probe);
        }
        if (claim) {
            int pair[2];
            if (socketpair(AF_UNIX, SOCK_DGRAM, 0, pair)) return errno;
            pane.completionReader = [[NSFileHandle alloc] initWithFileDescriptor:pair[0] closeOnDealloc:YES];
            pane.completionWriter = [[NSFileHandle alloc] initWithFileDescriptor:pair[1] closeOnDealloc:YES];
            if (fcntl(pair[0], F_SETFD, FD_CLOEXEC) || fcntl(pair[1], F_SETFD, FD_CLOEXEC)) return errno;
        }
        NSTimeInterval started = NSProcessInfo.processInfo.systemUptime;
        dispatch_semaphore_t ready = dispatch_semaphore_create(0);
        __block int error = 0;
        // Exec returns admission failures as errno, not unsolicited stderr.
        FILE *stderr_stream = quietPrepare ? NULL : thread_stderr;
        herdr_extension_connect(^(NSXPCConnection *connection, NSError *failure) {
            pane.connection = connection;
            // ExtensionFoundation and Cocoa error numbers are not POSIX errno.
            // In particular, framework code 1 must not masquerade as EPERM.
            error = failure ? ([failure.domain isEqualToString:NSPOSIXErrorDomain] ? (int)failure.code : EIO) : 0;
            if (failure) NSLog(@"Herdr extension launch failed: %@", failure);
            // The caller prints only strerror; keep the framework error visible on the command's stderr.
            if (failure && stderr_stream) fprintf(stderr_stream, "herdr worker launch failed: %s %ld: %s\n", failure.domain.UTF8String, (long)failure.code, failure.localizedDescription.UTF8String);
            dispatch_semaphore_signal(ready);
        });
        dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
        if (error) return error;
        __weak RemotePane *weak = pane;
        pane.connection.interruptionHandler = ^{ weak.interrupted = YES; };
        pane.connection.invalidationHandler = ^{ weak.interrupted = YES; };
        pane.request = generation ?: NSUUID.UUID;
        SpawnBroker *lease = nil;
        if (claim) {
            lease = pane.connection.exportedObject;
            if (![lease isKindOfClass:SpawnBroker.class]) {
                herdr_extension_disconnect(pane.connection);
                return EPROTO;
            }
            lease.leaseConnection = pane.connection;
            lease.leaseRequest = pane.request;
            lease.claimLease = claim;
            if (configureLease) configureLease(lease);
        }
        pane.connection.remoteObjectInterface = herdr_pane_wire_interface();
        [pane.connection resume];
        pane.proxy = [pane.connection synchronousRemoteObjectProxyWithErrorHandler:^(NSError *failure) { (void)failure; }];
        NSMutableArray *env = [NSMutableArray array];
        for (size_t i = 0; envp && envp[i]; i++) [env addObject:@(envp[i])];
        __block int fd = -1, err_fd = -1;
        BOOL separate = options->separate_stderr != 0;
        __block pid_t workerPid = 0;
        error = EPIPE;
        void (^prepared)(int, NSFileHandle *, NSFileHandle *, int) = ^(int code, NSFileHandle *handle, NSFileHandle *errorHandle, int pid) {
            workerPid = pid;
            error = code ?: (pid > 0 ? 0 : EPROTO);
            NSFileHandle *retainedErrors = separate ? errorHandle : nil;
            if (!error) error = herdr_copy_pane_channels(handle, retainedErrors, separate, &fd, &err_fd);
            if (!error) {
                pane.output = handle;
                pane.errorOutput = retainedErrors;
            }
            if (code && stderr_stream) fprintf(stderr_stream, "herdr worker %d refused spawn: %s\n", pid, strerror(code));
        };
        NSData *nativeSetup = lease.process.nativeSpawnSetup;
        if (nativeSetup) [pane.proxy prepareNativePaneV1:pane.request image:@(command) pid:logicalPID argv:argv cwd:cwdBookmark directory:directory env:env handles:handles slots:slots setup:nativeSetup reply:prepared];
        else if (argv) [pane.proxy prepareRegisteredPaneV2:pane.request image:@(command) pid:logicalPID argv:argv cwd:cwdBookmark directory:directory env:env handles:handles slots:slots executable:executable continuation:continuation reply:prepared];
        else [pane.proxy preparePaneV1:pane.request command:@(command) cwd:cwdBookmark home:homeBookmark documents:documentsBookmark probe:pane.probeDirectory env:env cols:cols rows:rows tty:options->tty != 0 separateStderr:separate reply:prepared];
        if (pane.probeDirectory && rmdir(pane.probeDirectory.fileSystemRepresentation) == 0) pane.probeDirectory = nil;
        if (!error && fd < 0) error = EPROTO;
        // A claimed PID is not authority to observe a different OS process.
        BOOL interactive = !argv && options->tty && !separate;
        if (!error && (lease || interactive) && pane.connection.processIdentifier != workerPid) error = EPROTO;
        if (!error && interactive) {
            error = EPIPE;
            [pane.proxy copyLogicalTerminalV1:pane.request reply:^(int code, NSFileHandle *input, NSFileHandle *output) {
                error = code;
                if (error || (!input && !output)) return;
                if (!input || !output) { error = EPROTO; return; }
                SpawnBroker *owner = pane.connection.exportedObject;
                if (![owner isKindOfClass:SpawnBroker.class]) { error = EPROTO; return; }
                owner.leaseConnection = pane.connection;
                owner.leasePID = workerPid;
                error = -herdr_host_attach_terminal((__bridge void *)owner, fd, output.fileDescriptor, -1, input.fileDescriptor);
                if (!error) owner.process.executor = pane;
            }];
        }
        if (!error) {
            void (^onExit)(int) = nil;
            if (lease) onExit = ^(int status) {
                RemotePane *ended = weak;
                // A directed signal may kill this executor before it can send
                // completion. Publish its exit only after preserving its live
                // descendants, so a concurrent reap cannot tear them down.
                if (ended && !ended.cancelled) [lease adoptChildrenAfterExecutorExit];
                ended.executorExit = status < 0 ? -1 : status + 1;
                if (ended.retireBroker) ended.retireBroker();
            };
            error = herdr_extension_observe(pane.connection, workerPid, onExit);
        }
        if (!error && lease) {
            lease.leasePID = workerPid;
            // Device sandboxes deny KERN_PROC_PID for other extensions. The
            // broker owns stop/continue there and for Simulator logical panes.
            @synchronized (lease.processDomain) {
                pane.brokerJobControl = (!TARGET_OS_SIMULATOR && !TARGET_OS_OSX) || lease.processDomain.terminalStreams != nil;
            }
            if (pane.brokerJobControl) pane.kernelPID = workerPid;
            else {
                struct kinfo_proc info = {0};
                pane.kernelIdentityError = executor_info(workerPid, &info);
                if (!pane.kernelIdentityError) {
                    pane.kernelStart = info.kp_proc.p_starttime;
                    pane.kernelPID = workerPid;
                }
            }
            pane.retireBroker = ^{ [lease closeAttachments]; };
            NSXPCListenerEndpoint *endpoint = [lease openAttachments];
            error = EPIPE;
            if (endpoint) {
                BrokerChild *child = lease.process;
                [pane.proxy bindBrokerEndpointV2:pane.request endpoint:endpoint mask:child.fileMask
                    priority:child.inheritedPriority ignoreHup:child.ignoreHup reply:^(int code) { error = code; }];
            }
        }
        NSLog(@"Herdr extension prepare: real_pid=%d error=%d startup_ms=%.3f", workerPid, error, (NSProcessInfo.processInfo.systemUptime - started) * 1000);
        if (error) {
            int spawnError = error;
            if (fd >= 0) close(fd);
            if (err_fd >= 0) close(err_fd);
            [pane.proxy terminate:^{}];
            herdr_extension_disconnect(pane.connection);
            return spawnError;
        }
        *fd_out = fd;
        options->stderr_fd = err_fd;
        *job_out = (__bridge_retained void *)pane;
        return 0;
    }
}
static int remote_pane_commit(RemotePane *pane, BOOL tracked, BOOL *acknowledged) {
    __block int result = EPIPE;
    __block BOOL replied = NO;
    void (^reply)(int) = ^(int error) { result = error; replied = YES; };
    if (tracked) {
        [pane.proxy commitTrackedPaneV1:pane.request completion:pane.completionWriter reply:reply];
        pane.completionWriter = nil;
    } else [pane.proxy commitPaneV1:pane.request reply:reply];
    *acknowledged = replied;
    return result;
}

int herdr_pane_poll(void *job, int *status_out) {
    return herdr_pane_poll_usage(job, status_out, NULL, NULL);
}
int herdr_pane_poll_usage(void *job, int *status_out, struct rusage *usage_out, int *usage_available) {
    return remote_pane_poll_usage(job, status_out, usage_out, usage_available, YES, NULL);
}
static int remote_pane_completion(RemotePane *pane, int *status, struct rusage *usage, int *available) {
    if (!pane.completionReader) return 0;
    herdr_pane_completion record;
    @synchronized (pane) {
        if (!pane.completion) {
            // One extra byte detects an invalid oversized frame without relying
            // on current sender structures being the same in a future build.
            unsigned char bytes[sizeof(record) + 1];
            ssize_t count = recv(pane.completionReader.fileDescriptor, bytes, sizeof(bytes), MSG_DONTWAIT);
            if (count < 0) {
                int error = errno;
                // Darwin resets the datagram socket when the worker drops
                // its peer. The kernel death notification may still be pending.
                return (error == EAGAIN || error == EINTR || error == ECONNRESET) ? 0 : -error;
            }
            if (!count) return 0; // Death may precede a completion frame.
            if (count != sizeof(record)) return -EPROTO;
            pane.completion = [NSData dataWithBytes:bytes length:sizeof(record)];
        }
        memcpy(&record, pane.completion.bytes, sizeof(record));
    }
    if (record.result == 1) {
        *status = record.status;
        if (record.usage_available && usage) *usage = record.usage;
        if (available) *available = record.usage_available;
    }
    return record.result == 1 || record.result < 0 ? record.result : -EPROTO;
}
static int remote_pane_poll_usage(void *job, int *status_out, struct rusage *usage_out, int *usage_available, BOOL waitForHangup, int *waitStatus) {
    if (usage_available) *usage_available = 0;
    RemotePane *pane = (__bridge RemotePane *)job;
    if (!pane || !status_out) return -EINVAL;
    // An executor that exits after the runner sent its report does not override
    // the logical command's status. Read the death notice before probing the
    // completion socket so a report sent before death is already observable.
    int executorExit = pane.executorExit;
    int completion = remote_pane_completion(pane, status_out, usage_out, usage_available);
    if (completion == 1) {
        if (waitStatus) *waitStatus = W_EXITCODE(*status_out, 0);
        return completion;
    }
    BOOL tracked = pane.completionReader != nil;
    if (executorExit != 0) {
        int raw = executorExit - 1;
        if (executorExit < 0) {
            // NOTE_EXIT confirms this generation is dead, even when Darwin
            // withholds NOTE_EXITSTATUS. Report the broker's death fallback,
            // not a transport error and not a claimed kernel exit status.
            @synchronized (pane) { raw = W_EXITCODE(0, pane.acknowledgedSignal ?: SIGKILL); }
        }
        if (WIFSIGNALED(raw)) *status_out = 128 + WTERMSIG(raw);
        else if (WIFEXITED(raw)) *status_out = WEXITSTATUS(raw);
        else return -EIO;
        if (waitStatus) *waitStatus = raw;
        return 1;
    }
    if (completion < 0 && !(tracked && completion == -EPIPE)) return completion;
    if (pane.cancelled && !waitStatus) { *status_out = 137; return 1; }
    if (pane.interrupted) return tracked ? 0 : -EPIPE;
    // A tracked executor may be stopped and cannot answer synchronous XPC.
    // Its completion datagram and exit watch remain readable in the host.
    if (waitStatus && pane.completionReader) return 0;
    // The worker closes its socket streams before publishing completion. A
    // hangup is observable even with unread output; keep polling local until
    // then instead of waking the worker with an XPC request on every poll.
    if (waitForHangup) {
        struct pollfd output = {.fd = pane.output.fileDescriptor, .events = POLLIN};
        int ready = poll(&output, 1, 0);
        if (ready < 0) return errno == EINTR ? 0 : -errno;
        if (output.revents & POLLNVAL) return -EBADF;
        if (!(output.revents & (POLLHUP | POLLERR))) return 0;
    }
    __block int result = -EPIPE;
    [pane.proxy pollUsage:^(int value, int status, NSData *usage) {
        result = value;
        if (value == 1) {
            *status_out = status;
            if (waitStatus) *waitStatus = W_EXITCODE(status, 0);
        }
        if (value == 1 && usage.length == sizeof(struct rusage)) {
            if (usage_out) memcpy(usage_out, usage.bytes, sizeof(struct rusage));
            if (usage_available) *usage_available = 1;
        }
    }];
    // XPC can notice the dead process before the kernel exit event. A
    // registered wait must not replace its pending POSIX status with EPIPE.
    if (result == -EPIPE) {
        pane.interrupted = YES;
        if (tracked) return 0;
    }
    return result;
}
int herdr_pane_state(void *job, char *command, size_t capacity, int *pid_out) {
    RemotePane *pane = (__bridge RemotePane *)job;
    if (!pane || !command || !capacity || !pid_out) return EINVAL;
    if (pane.interrupted) return ESRCH;
    __block int result = EPIPE;
    [pane.proxy state:^(int error, NSString *name, int pid) {
        result = error;
        if (!error && ![name getCString:command maxLength:capacity encoding:NSUTF8StringEncoding]) result = ENOSPC;
        *pid_out = pid;
    }];
    return result;
}
int herdr_pane_resize(void *job, unsigned cols, unsigned rows) {
    RemotePane *pane = (__bridge RemotePane *)job;
    if (!pane || pane.interrupted) return ESRCH;
    __block int result = EPIPE;
    [pane.proxy resize:cols rows:rows reply:^(int error) { result = error; }];
    return result;
}
int herdr_pane_close_stdin(void *job) {
    RemotePane *pane = (__bridge RemotePane *)job;
    if (!pane || pane.interrupted) return ESRCH;
    __block int result = EPIPE;
    [pane.proxy closeInput:^(int error) { result = error; }];
    return result;
}
int herdr_pane_interrupt(void *job) {
    RemotePane *pane = (__bridge RemotePane *)job;
    if (!pane || pane.interrupted) return ESRCH;
    SpawnBroker *broker = pane.connection.exportedObject;
    ProcessDomain *domain = [broker isKindOfClass:SpawnBroker.class] ? broker.processDomain : nil;
    pid_t foreground = 0;
    @synchronized (domain) {
        if (domain.terminalStreams && broker.process.executor == pane) {
            if (!(domain.terminalAttributes.lflag & ISIG) || domain.terminalAttributes.cc[VINTR] != 3) return ENOTSUP;
            foreground = domain.foregroundGroup;
        }
    }
    if (foreground) return -[broker processControl:HERDR_PROCESS_SIGNAL target:-foreground value:SIGINT];
    __block int result = EPIPE;
    [pane.proxy interrupt:^(int error) { result = error; }];
    return result;
}
static void hangup_logical_terminal(RemotePane *pane) {
    SpawnBroker *broker = pane.connection.exportedObject;
    ProcessDomain *domain = [broker isKindOfClass:SpawnBroker.class] ? broker.processDomain : nil;
    pid_t foreground = 0;
    @synchronized (domain) {
        if (domain.terminalStreams && broker.rootProcess.executor == pane && domain.foregroundGroup > 0) {
            foreground = domain.foregroundGroup;
            // A pane hangs up once even if cancel is followed by release.
            domain.foregroundGroup = 0;
        }
    }
    if (!foreground || [broker processControl:HERDR_PROCESS_SIGNAL target:-foreground value:SIGHUP]) return;
    // Give caught handlers time to finish, but do not keep the worker lease
    // forever when nohup, SIG_IGN or a handler chooses to keep running.
    // Do not query the worker while closing it. It may be inside the handler
    // or unable to service XPC; the stream itself reports when it has closed.
    struct pollfd stream = {.fd = pane.output.fileDescriptor, .events = 0};
    (void)poll(&stream, 1, 250);
}
static void terminate_stopped_executor(RemotePane *pane) {
    @synchronized (pane) {
        if (!observe_job_state(pane) && (pane.kernelStopped || pane.kernelStopRequested)) kill(pane.kernelPID, SIGKILL);
    }
}
int herdr_pane_cancel(void *job) {
    RemotePane *pane = (__bridge RemotePane *)job;
    if (!pane) return EINVAL;
    hangup_logical_terminal(pane);
    terminate_stopped_executor(pane);
    pane.cancelled = YES;
    pane.interrupted = YES;
    [pane.proxy terminate:^{}];
    herdr_extension_disconnect(pane.connection);
    return 0;
}
void herdr_pane_release(void *job) {
    if (!job) return;
    RemotePane *pane = (__bridge_transfer RemotePane *)job;
    if (!pane.cancelled) hangup_logical_terminal(pane);
    if (pane.retireBroker) pane.retireBroker();
    terminate_stopped_executor(pane);
    [pane.proxy releasePane];
    [pane.proxy terminate:^{}];
    herdr_extension_disconnect(pane.connection);
}

NSObject<HerdrSpawnBrokerWire> *herdr_spawn_broker(void (^terminal)(NSData *, void (^)(NSInteger, NSData *, NSString *))) {
    SpawnBroker *broker = [SpawnBroker new];
    broker.terminal = terminal;
    return broker;
}

// Each endpoint of a Darwin pipe has its own stat identity, retained by dup.
// A redirected file or a different scene's stream cannot claim this terminal.
static NSData *terminal_stream_identity(int fd) {
    struct stat info;
    if (fd < 0 || fstat(fd, &info) || !(S_ISFIFO(info.st_mode) || S_ISSOCK(info.st_mode))) return nil;
    uint64_t identity[] = {(uint64_t)info.st_dev, (uint64_t)info.st_ino};
    return [NSData dataWithBytes:identity length:sizeof(identity)];
}

static NSMapTable<NSData *, SpawnBroker *> *active_stream_terminals(void) {
    static NSMapTable<NSData *, SpawnBroker *> *terminals;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ terminals = [NSMapTable strongToWeakObjectsMapTable]; });
    return terminals;
}

__attribute__((used, visibility("default")))
int herdr_host_attach_terminal(void *scope, int input, int output, int error, int tty) {
    if (!scope) return -EINVAL;
    NSData *inputID = terminal_stream_identity(input);
    if (!inputID) return -ENOTTY;
    SpawnBroker *broker = (__bridge SpawnBroker *)scope;
    [broker ensureProcessDomain];
    ProcessDomain *domain = broker.processDomain;
    if (!domain) return -EAGAIN;
    NSMapTable *terminals = active_stream_terminals();
    @synchronized (terminals) {
        SpawnBroker *existing = [terminals objectForKey:inputID];
        if (existing && existing != broker) return -EBUSY;
        @synchronized (domain) {
            if (domain.terminalStreams) return [domain.terminalStreams.firstObject isEqual:inputID] ? 0 : -EBUSY;
            if (domain.terminalDevice) return -EBUSY;
            NSMutableArray<NSData *> *streams = [NSMutableArray arrayWithObject:inputID];
            const int aliases[] = {output, error, tty};
            for (size_t i = 0; i < sizeof(aliases) / sizeof(*aliases); i++) {
                NSData *identity = terminal_stream_identity(aliases[i]);
                if (identity && ![streams containsObject:identity]) [streams addObject:identity];
            }
            herdr_terminal_state attributes = {
                .iflag = ICRNL | IXON, .oflag = OPOST | ONLCR, .cflag = CS8 | CREAD,
                .lflag = ICANON | ECHO | ISIG | IEXTEN, .ispeed = B38400, .ospeed = B38400,
            };
            memset(attributes.cc, _POSIX_VDISABLE, sizeof(attributes.cc));
            attributes.cc[VINTR] = 3;
            attributes.cc[VQUIT] = 28;
            attributes.cc[VERASE] = 127;
            attributes.cc[VKILL] = 21;
            attributes.cc[VEOF] = 4;
            attributes.cc[VSUSP] = 26;
            attributes.cc[VSTART] = 17;
            attributes.cc[VSTOP] = 19;
            attributes.cc[VMIN] = 1;
            attributes.cc[VTIME] = 0;
            domain.terminalStreams = streams;
            domain.terminalAttributes = attributes;
        }
        [terminals setObject:broker forKey:inputID];
    }
    return 0;
}

__attribute__((used, visibility("default")))
int herdr_host_stream_terminal(void *scope, int fd, int operation, int value, void *attrs) {
    if (!scope) return -EINVAL;
    SpawnBroker *broker = (__bridge SpawnBroker *)scope;
    ProcessDomain *domain = broker.processDomain;
    NSData *identity = terminal_stream_identity(fd);
    if (!identity || !domain) return -ENOTTY;
    @synchronized (domain) {
        if ((![domain.terminalStreams containsObject:identity] && ![domain.commandTerminalInput isEqual:identity]) ||
            !broker.process.processAdmitted || broker.process.session != domain.terminalSession) return -ENOTTY;
        switch (operation) {
            case HERDR_TTY_GETATTR: {
                if (!attrs) return -EFAULT;
                herdr_terminal_state attributes = domain.terminalAttributes;
                memcpy(attrs, &attributes, sizeof(attributes));
                return 0;
            }
            case HERDR_TTY_SETATTR: {
                if (!attrs) return -EFAULT;
                if (value != TCSANOW && value != TCSADRAIN && value != TCSAFLUSH) return -EINVAL;
                herdr_terminal_state attributes;
                memcpy(&attributes, attrs, sizeof(attributes));
                domain.terminalAttributes = attributes;
                return 0;
            }
            case HERDR_TTY_GETPGRP:
                return value == 0 ? domain.foregroundGroup : -EINVAL;
            case HERDR_TTY_SETPGRP:
                if (value <= 0) return -EINVAL;
                for (BrokerChild *member in domain.processes.objectEnumerator) {
                    if (member.processAdmitted && member.pgid == value && member.session == domain.terminalSession) {
                        domain.foregroundGroup = value;
                        return 0;
                    }
                }
                return -EPERM;
            default: return -EINVAL;
        }
    }
}

__attribute__((used, visibility("default")))
int herdr_host_terminal_key(int input, unsigned char key) {
    NSData *identity = terminal_stream_identity(input);
    if (!identity) return 0;
    NSMapTable *terminals = active_stream_terminals();
    SpawnBroker *broker;
    @synchronized (terminals) { broker = [terminals objectForKey:identity]; }
    ProcessDomain *domain = broker.processDomain;
    if (!domain) return 0;
    pid_t group;
    @synchronized (domain) {
        herdr_terminal_state attributes = domain.terminalAttributes;
        if (!broker.process.processAdmitted || !(attributes.lflag & ISIG) ||
            key == _POSIX_VDISABLE || key != attributes.cc[VSUSP]) return 0;
        group = domain.foregroundGroup;
    }
    // Do not forward a configured suspend character to the shell as input.
    // A root shell's own group need not have a stoppable executor.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [broker processControl:HERDR_PROCESS_SIGNAL target:-group value:SIGTSTP];
    });
    return 1;
}

// Host-launched guests do not have an inbound worker connection. Give each
// generation its own broker scope and use the same receipt client locally.
__attribute__((used, visibility("default"))) void *herdr_host_registered_scope(void) {
    return (__bridge_retained void *)herdr_spawn_broker(^(NSData *request, void (^reply)(NSInteger, NSData *, NSString *)) {
        reply(ENOTSUP, [NSData data], @"");
    });
}
__attribute__((used, visibility("default"))) int herdr_host_process_control(void *scope, int operation, pid_t target, int value) {
    @autoreleasepool {
        return scope ? [(__bridge SpawnBroker *)scope processControl:operation target:target value:value] : -EINVAL;
    }
}
__attribute__((used, visibility("default"))) void herdr_host_retire_registered_scope(void *scope) {
    SpawnBroker *broker = (__bridge SpawnBroker *)scope;
    ProcessDomain *domain = broker.processDomain;
    NSMapTable *terminals = active_stream_terminals();
    @synchronized (terminals) {
        @synchronized (domain) {
            NSData *identity = domain.terminalStreams.firstObject;
            if (identity && [terminals objectForKey:identity] == broker) [terminals removeObjectForKey:identity];
            domain.terminalStreams = nil;
        }
    }
    [broker retireRegisteredScope];
}
__attribute__((used, visibility("default"))) void herdr_host_release_registered_scope(void *scope) {
    @autoreleasepool { (void)(__bridge_transfer SpawnBroker *)scope; }
}
__attribute__((used, visibility("default"))) int herdr_host_prepare_registered_child(void *scope,
    const char *image, const char *const *argv, int cwd, int executable, const char *const *envp,
    const herdr_process_descriptor *descriptors, size_t count, const void *metadata, size_t size, void **out) {
    if (!out) return EINVAL;
    *out = NULL;
    if (!scope) return EINVAL;
    @autoreleasepool {
        SpawnBroker *broker = (__bridge SpawnBroker *)scope;
        int error;
        HerdrHostRegisteredChild *child = herdr_prepare_host_registered_child(^id<HerdrSpawnBrokerWire> { return broker; },
            image, argv, cwd, executable, envp, descriptors, count, metadata, size, NULL, &error);
        if (child) *out = (__bridge_retained void *)child;
        return error;
    }
}
__attribute__((used, visibility("default"))) int herdr_host_prepare_native_exec(void *scope,
    const char *image, const char *const *argv, int cwd, const char *const *envp, const int streams[3], void **out) {
    if (!out) return EINVAL;
    *out = NULL;
    if (!scope || !streams) return EINVAL;
    @autoreleasepool {
        const char *name = wasi_native_exec_image(image);
        if (!name) return ENOENT;
        SpawnBroker *broker = (__bridge SpawnBroker *)scope;
        const herdr_process_descriptor descriptors[] = {
            {.fd = streams[0], .slot = 0}, {.fd = streams[1], .slot = 1}, {.fd = streams[2], .slot = 2}
        };
        int error;
        HerdrHostRegisteredChild *job = prepare_registered_child(^id<HerdrSpawnBrokerWire> { return broker; },
            name, argv, cwd, -1, envp, descriptors, 3, NULL, 0, nil, nil, nil,
            ^(NSUUID *request, NSString *name, NSArray *args, NSFileHandle *directory, NSArray *env,
                NSArray *handles, NSData *slots, void (^reply)(int, NSFileHandle *, NSFileHandle *)) {
                [broker prepareRootExec:request image:name argv:args cwd:directory env:env handles:handles slots:slots reply:reply];
            }, &error);
        if (job) *out = (__bridge_retained void *)job;
        return error;
    }
}
static int prepare_host_indexed_fork(void *scope, const char *engine, const char *const *argv, int cwd, int executable, int continuation,
    const char *const *envp, const herdr_process_descriptor *descriptors, size_t count, const void *metadata, size_t size, void **out) {
    if (!out) return EINVAL;
    *out = NULL;
    if (!scope || executable < 0 || continuation < 0) return EINVAL;
    if (NSThread.isMainThread) return EDEADLK;
    if (!herdr_process_table_is_exact(metadata, size)) return EINVAL;
    int error = herdr_check_process_executable(continuation);
    if (error) return error;
    int copy = fcntl(continuation, F_DUPFD_CLOEXEC, 0);
    if (copy < 0) return errno;
    @autoreleasepool {
        NSFileHandle *snapshot = [[NSFileHandle alloc] initWithFileDescriptor:copy closeOnDealloc:YES];
        SpawnBroker *broker = (__bridge SpawnBroker *)scope;
        HerdrHostRegisteredChild *child = herdr_prepare_host_registered_child(^id<HerdrSpawnBrokerWire> { return broker; },
            engine, argv, cwd, executable, envp, descriptors, count, metadata, size, snapshot, &error);
        if (!child) return error;
        *out = (__bridge_retained void *)child;
        return 0;
    }
}

__attribute__((used, visibility("default")))
int herdr_host_prepare_indexed_fork(void *scope, const char *const *argv, int cwd, int executable, int continuation,
    const char *const *envp, const herdr_process_descriptor *descriptors, size_t count, const void *metadata, size_t size, void **out) {
    return prepare_host_indexed_fork(scope, "wasmkit", argv, cwd, executable, continuation, envp, descriptors, count, metadata, size, out);
}

__attribute__((used, visibility("default")))
int herdr_host_prepare_indexed_jsc_fork(void *scope, const char *const *argv, int cwd, int executable, int continuation,
    const char *const *envp, const herdr_process_descriptor *descriptors, size_t count, const void *metadata, size_t size, void **out) {
    return prepare_host_indexed_fork(scope, "wasm-jsc", argv, cwd, executable, continuation, envp, descriptors, count, metadata, size, out);
}

__attribute__((used, visibility("default")))
int herdr_host_prepare_indexed_aot_fork(void *scope, const char *const *argv, int cwd, int executable, int continuation,
    const char *const *envp, const herdr_process_descriptor *descriptors, size_t count, const void *metadata, size_t size, void **out) {
    return prepare_host_indexed_fork(scope, "wasm-aot", argv, cwd, executable, continuation, envp, descriptors, count, metadata, size, out);
}

__attribute__((used, visibility("default"))) int herdr_host_commit_registered_child(void *handle, pid_t *pid) {
    @autoreleasepool { return handle ? [(__bridge HerdrHostRegisteredChild *)handle commit:pid] : EINVAL; }
}
__attribute__((used, visibility("default"))) int herdr_host_reap_registered_child(void *handle, int *status) {
    @autoreleasepool { return handle ? [(__bridge HerdrHostRegisteredChild *)handle reap:status] : -EINVAL; }
}
__attribute__((used, visibility("default"))) int herdr_host_peek_registered_child(void *handle) {
    @autoreleasepool { return handle ? [(__bridge HerdrHostRegisteredChild *)handle peek] : -EINVAL; }
}
__attribute__((used, visibility("default"))) void herdr_host_release_registered_child(void *handle) {
    @autoreleasepool { (void)(__bridge_transfer HerdrHostRegisteredChild *)handle; }
}

__attribute__((used, visibility("default"))) int ashell_pane_spawn_ex(const char *command, const char *cwd, unsigned cols, unsigned rows, const char *const *env, herdr_pane_options *options, int *fd, void **job) { return herdr_pane_spawn_ex(command, cwd, cols, rows, env, options, fd, job); }
__attribute__((used, visibility("default"))) int ashell_pane_poll(void *job, int *status) { return herdr_pane_poll(job, status); }
__attribute__((used, visibility("default"))) int ashell_pane_close_stdin(void *job) { return herdr_pane_close_stdin(job); }
__attribute__((used, visibility("default"))) int ashell_pane_cancel(void *job) { return herdr_pane_cancel(job); }
__attribute__((used, visibility("default"))) void ashell_pane_release(void *job) { herdr_pane_release(job); }

__attribute__((used, visibility("default"))) int ashell_pane_poll_usage(void *job, int *status, struct rusage *usage, int *available) { return herdr_pane_poll_usage(job, status, usage, available); }
__attribute__((used, visibility("default"))) int ashell_pane_resize(void *job, unsigned cols, unsigned rows) { return herdr_pane_resize(job, cols, rows); }
__attribute__((used, visibility("default"))) int ashell_pane_interrupt(void *job) { return herdr_pane_interrupt(job); }

// The app compiles the existing runner under a distinct ABI; no new target or archive.
#define ASHELL_HOST_PANE 1
#define herdr_pane_spawn ashell_host_pane_spawn
#define herdr_pane_spawn_ex ashell_host_pane_spawn_ex
#define herdr_pane_poll ashell_host_pane_poll
#define herdr_pane_poll_usage ashell_host_pane_poll_usage
#define herdr_pane_state ashell_host_pane_state
#define herdr_pane_resize ashell_host_pane_resize
#define herdr_pane_close_stdin ashell_host_pane_close_stdin
#define herdr_pane_interrupt ashell_host_pane_interrupt
#define herdr_pane_cancel ashell_host_pane_cancel
#define herdr_pane_release ashell_host_pane_release
#include "../herdr-host-bridge/native-pane/herdr_pane.m"
