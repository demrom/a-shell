import ExtensionFoundation
import Foundation
import os

extension AppExtensionPoint {
    @Definition
    static var herdrPane: AppExtensionPoint { Name("HerdrPane") }
}

// A liveness notification alone is not a POSIX wait status. Request the
// kernel's status where allowed, otherwise keep that distinction explicit.
final class ExecutorExitWatch {
    private let source: DispatchSourceRead

    init(pid: pid_t, onExit: @escaping (Int32?) -> Void) throws {
        let queue = kqueue()
        guard queue >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        func fail(_ error: Int32) -> NSError {
            close(queue)
            return NSError(domain: NSPOSIXErrorDomain, code: Int(error))
        }
        guard fcntl(queue, F_SETFD, FD_CLOEXEC) != -1 else { throw fail(errno) }
        let statusFlag = UInt32(NOTE_EXITSTATUS)
        var change = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                            fflags: NOTE_EXIT | statusFlag, data: 0, udata: nil)
        if kevent(queue, &change, 1, nil, 0, nil) == -1 {
            let error = errno
            guard error == EACCES || error == EPERM || error == EINVAL || error == ENOTSUP else { throw fail(error) }
            change.fflags = NOTE_EXIT
            guard kevent(queue, &change, 1, nil, 0, nil) != -1 else { throw fail(errno) }
        }
        source = DispatchSource.makeReadSource(fileDescriptor: queue, queue: .main)
        source.setCancelHandler { close(queue) }
        source.setEventHandler {
            var event = kevent()
            var deadline = timespec(tv_sec: 0, tv_nsec: 0)
            guard kevent(queue, nil, 0, &event, 1, &deadline) == 1,
                  event.ident == UInt(pid), event.fflags & NOTE_EXIT != 0 else { return }
            let status = event.fflags & statusFlag != 0 && (0...0xffff).contains(event.data) ? Int32(event.data) : nil
            onExit(status)
        }
    }

    func start() { source.activate() }
    func cancel() { source.cancel() }
}

// Process lifetime and discovery belong to MainActor. Blocking C ABI calls wait
// only on the original Herdr runner thread, never on the UI actor.
@MainActor
final class HerdrWorkerPool {
    static let shared = HerdrWorkerPool()
    private enum Slot {
        case launching(UUID)
        case connected(UUID, AppExtensionProcess, NSXPCConnection, ExecutorExitWatch?)
        case retiring(UUID, ExecutorExitWatch?)

        var generation: UUID {
            switch self {
            case .launching(let generation), .connected(let generation, _, _, _), .retiring(let generation, _): generation
            }
        }
    }
    private var slots: [String: Slot] = [:]

    func connect() async throws -> NSXPCConnection {
        let monitor = try await AppExtensionPoint.Monitor(appExtensionPoint: .herdrPane)
        for _ in 0..<100 {
            let configured = Bundle.main.object(forInfoDictionaryKey: "HerdrWorkerCount")
            let capacity = (configured as? NSNumber)?.intValue ?? Int(configured as? String ?? "") ?? 0
            if capacity > 0 && slots.count >= capacity {
                if slots.values.contains(where: { if case .retiring = $0 { return true }; return false }) {
                    try await Task.sleep(for: .milliseconds(100))
                    continue
                }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC), userInfo: [NSLocalizedDescriptionKey: "All Herdr shell workers are in use. Close a pane before opening another."])
            }
            if let identity = monitor.identities.sorted(by: { $0.bundleIdentifier < $1.bundleIdentifier }).first(where: { slots[$0.bundleIdentifier] == nil }) {
                let key = identity.bundleIdentifier
                let generation = UUID()
                slots[key] = .launching(generation)
                do {
                    let process = try await AppExtensionProcess(configuration: .init(appExtensionIdentity: identity, onInterruption: {
                        Task { @MainActor in
                            guard self.slots[key]?.generation == generation else { return }
                            // A connected worker is retired using its spawn-reply PID.
                            if case .launching = self.slots[key] {
                                self.slots.removeValue(forKey: key)
                            }
                        }
                    }))
                    guard slots[key]?.generation == generation else {
                        process.invalidate()
                        throw CancellationError()
                    }
                    let connection = try process.makeXPCConnection()
                    connection.exportedInterface = NSXPCInterface(with: HerdrSpawnBrokerWire.self)
                    connection.exportedObject = herdr_spawn_broker { request, reply in
                        TermControlService.shared.terminal(request, reply: reply)
                    }
                    slots[key] = .connected(generation, process, connection, nil)
                    return connection
                } catch {
                    if slots[key]?.generation == generation { slots.removeValue(forKey: key) }
                    throw error
                }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT), userInfo: [NSLocalizedDescriptionKey: "Herdr shell worker discovery timed out"])
    }

    func observe(_ connection: NSXPCConnection, pid: pid_t, onExit: ((Int32) -> Void)?) -> Int32 {
        for (key, slot) in slots {
            guard case .connected(let generation, let process, let stored, nil) = slot, stored === connection else { continue }
            do {
                let exit = try ExecutorExitWatch(pid: pid) { [weak self] status in
                    Task { @MainActor in
                        guard let self, let current = self.slots[key], current.generation == generation else { return }
                        let source: ExecutorExitWatch?
                        switch current {
                        case .connected(_, _, _, let value), .retiring(_, let value): source = value
                        case .launching: return
                        }
                        source?.cancel()
                        onExit?(status ?? -1)
                        connection.invalidate()
                        process.invalidate()
                        self.slots.removeValue(forKey: key)
                    }
                }
                slots[key] = .connected(generation, process, connection, exit)
                exit.start()
                return 0
            } catch { return Int32((error as NSError).code) }
        }
        return ESRCH
    }

    func disconnect(_ connection: NSXPCConnection) {
        for (key, slot) in slots {
            guard case .connected(let generation, let process, let stored, let exit) = slot, stored === connection else { continue }
            if exit == nil {
                connection.invalidate()
                process.invalidate()
                slots.removeValue(forKey: key)
                return
            }
            slots[key] = .retiring(generation, exit)
            // Keep the process assertion until exit, with a deadline if observation fails.
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                guard case .retiring(let current, let source) = self.slots[key], current == generation else { return }
                source?.cancel()
                connection.invalidate()
                process.invalidate()
                self.slots.removeValue(forKey: key)
            }
            return
        }
    }
}

@_cdecl("herdr_extension_observe")
func herdrExtensionObserve(_ connection: NSXPCConnection, _ pid: pid_t, _ onExit: (@convention(block) (Int32) -> Void)?) -> Int32 {
    guard #available(iOS 26.0, *) else { return ENOTSUP }
    guard pid > 0 else { return EINVAL }
    guard !Thread.isMainThread else { return EDEADLK }
    let registered = DispatchSemaphore(value: 0)
    let status = OSAllocatedUnfairLock(initialState: EPIPE)
    Task { @MainActor in
        let result = HerdrWorkerPool.shared.observe(connection, pid: pid, onExit: onExit)
        status.withLock { $0 = result }
        registered.signal()
    }
    // A registration arriving after the deadline cannot commit the worker.
    guard registered.wait(timeout: .now() + 1) == .success else { return ETIMEDOUT }
    return status.withLock { $0 }
}

@_cdecl("herdr_extension_disconnect")
func herdrExtensionDisconnect(_ connection: NSXPCConnection) {
    Task { @MainActor in HerdrWorkerPool.shared.disconnect(connection) }
}

@_cdecl("herdr_extension_connect")
func herdrExtensionConnect(_ callback: @escaping @convention(block) (NSXPCConnection?, NSError?) -> Void) {
    Task { @MainActor in
        do { callback(try await HerdrWorkerPool.shared.connect(), nil) }
        catch { callback(nil, error as NSError) }
    }
}
