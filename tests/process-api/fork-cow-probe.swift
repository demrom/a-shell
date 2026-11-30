// SPDX-License-Identifier: 0BSD
// Test-only host/ExtensionKit peer; never link into a shipping target.
import Darwin
import ExtensionFoundation
import Foundation
import XPC

@available(iOS 26.0, macOS 26.0, *)
enum ForkCOWProbe {
    private static let bytes = 32 * 1024 * 1024
    private static let page = Int(getpagesize())

    private static func footprint() -> String {
        var info = task_vm_info_data_t()
        let capacity = MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return "task_info=\(status)" }
        return "footprint=\(info.phys_footprint) resident=\(info.resident_size)"
    }

    private static func kernelPID() -> String {
        // ios_system interposes getpid for guest commands, including the idle worker.
        var pid: pid_t = 0
        let status = pid_for_task(mach_task_self_, &pid)
        return status == KERN_SUCCESS ? "\(pid)" : "pid_for_task=\(status)"
    }

    private static func region(_ pointer: UnsafeMutableRawPointer) -> String {
        var address = vm_address_t(UInt(bitPattern: pointer))
        var size: vm_size_t = 0
        var depth: natural_t = 0
        var info = vm_region_submap_info_data_64_t()
        let capacity =
            MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                vm_region_recurse_64(mach_task_self_, &address, &size, &depth, $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return "vm_region_recurse_64=\(status)" }
        return
            "shareMode=\(info.share_mode) residentPages=\(info.pages_resident) shadowDepth=\(info.shadow_depth)"
    }

    private static func pages(_ pointer: UnsafeMutableRawPointer, equal value: UInt8) -> Bool {
        stride(from: 0, to: bytes, by: page).allSatisfy {
            pointer.load(fromByteOffset: $0, as: UInt8.self) == value
        }
    }

    private static func write(_ pointer: UnsafeMutableRawPointer, _ value: UInt8) {
        for offset in stride(from: 0, to: bytes, by: page) {
            pointer.storeBytes(of: value, toByteOffset: offset, as: UInt8.self)
        }
    }

    @MainActor static func run(in point: AppExtensionPoint, worker: String, mode: String) async
        -> String
    {
        do {
            let monitor = try await AppExtensionPoint.Monitor(appExtensionPoint: point)
            for _ in 0..<50 {
                if let identity = monitor.identities.first(where: { $0.bundleIdentifier == worker })
                {
                    let process = try launch(identity)
                    defer { process.invalidate() }
                    switch mode {
                    case "missing":
                        let session = try process.makeXPCSession()
                        try session.activate()
                        defer { session.cancel(reason: "fork COW negative control finished") }
                        return await send(XPCDictionary(), via: session)
                    case "memcpy", "vm_copy":
                        return await run(process, copy: mode == "vm_copy")
                    default:
                        return "unknown fork COW mode"
                    }
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            return "AppExtensionPoint.Monitor: missing identity \(worker)"
        } catch {
            return "ExtensionKit: \(String(reflecting: error))"
        }
    }

    @MainActor private static func launch(_ identity: AppExtensionIdentity) throws
        -> AppExtensionProcess
    {
        try AppExtensionProcess(
            configuration: .init(appExtensionIdentity: identity, onInterruption: {}))
    }

    @MainActor private static func run(_ process: AppExtensionProcess, copy: Bool) async -> String {
        let before = footprint()
        guard let source = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
            source != MAP_FAILED
        else { return "source-mmap errno=\(errno)" }
        defer { _ = munmap(source, bytes) }
        guard let shared = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON, -1, 0),
            shared != MAP_FAILED
        else { return "shared-mmap errno=\(errno)" }
        defer { _ = munmap(shared, bytes) }
        write(source, 0x31)
        let touched = footprint()
        // Box first: xpc.h warns that vm_copy can fragment an unboxed range.
        let object = xpc_shmem_create(shared, bytes)
        let boxed = footprint()
        if copy {
            let result = vm_copy(
                mach_task_self_, vm_address_t(UInt(bitPattern: source)), vm_size_t(bytes),
                vm_address_t(UInt(bitPattern: shared)))
            guard result == KERN_SUCCESS else { return "vm_copy kern_return=\(result)" }
        } else {
            shared.copyMemory(from: source, byteCount: bytes)
        }
        let copied = footprint()
        let sourceCopied = region(source)
        let sharedCopied = region(shared)
        source.storeBytes(of: UInt8(0x42), as: UInt8.self)
        let firstWrite = footprint()
        let sourceFirstWrite = region(source)
        write(source, 0x42)
        let allWrites = footprint()
        let sourceAllWrites = region(source)
        let sharedAllWrites = region(shared)
        do {
            let session = try process.makeXPCSession()
            // makeXPCSession returns an inactive session; sending before activation traps.
            try session.activate()
            defer { session.cancel(reason: "fork COW probe finished") }
            let request = XPCDictionary()
            request.withUnsafeUnderlyingDictionary {
                xpc_dictionary_set_value($0, "snapshot", object)
            }
            let child = await send(request, via: session)
            let sharedAlias = pages(shared, equal: 0x53)
            let sourceIsolated = pages(source, equal: 0x42)
            return
                "pid=\(kernelPID()) copy=\(copy ? "vm_copy" : "memcpy") before[\(before)] touched[\(touched)] boxed[\(boxed)] copied[\(copied)] firstWrite[\(firstWrite)] allWrites[\(allWrites)] sharedAlias=\(sharedAlias) sourceIsolated=\(sourceIsolated) child[\(child)]"
                + " sourceCopied[\(sourceCopied)] sourceFirstWrite[\(sourceFirstWrite)] sourceAllWrites[\(sourceAllWrites)]"
                + " sharedCopied[\(sharedCopied)] sharedAllWrites[\(sharedAllWrites)]"
        } catch {
            return "XPCSession: \(String(reflecting: error))"
        }
    }

    @MainActor private static func send(_ request: XPCDictionary, via session: XPCSession) async
        -> String
    {
        await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
            session.send(message: request) { result in
                switch result {
                case .success(let reply):
                    let report: String = reply["result"] ?? "missing result"
                    continuation.resume(returning: report)
                case .failure(let error):
                    continuation.resume(returning: "XPCSession.send: \(String(reflecting: error))")
                }
            }
        }
    }

    @MainActor static func workerConfiguration() -> ConnectionHandler {
        ConnectionHandler { incoming in
            incoming.accept(incomingMessageHandler: receive)
        }
    }

    private static func receive(_ request: XPCDictionary) -> XPCDictionary? {
        var reply = XPCDictionary()
        reply["result"] = inspect(request)
        return reply
    }

    private static func inspect(_ request: XPCDictionary) -> String {
        guard let object = request["snapshot", as: XPC_TYPE_SHMEM] else {
            return "missing XPC_TYPE_SHMEM"
        }
        var mapping: UnsafeMutableRawPointer?
        let before = footprint()
        let length = xpc_shmem_map(object, &mapping)
        guard let mapping, length != 0 else { return "xpc_shmem_map returned 0" }
        defer { _ = munmap(mapping, length) }
        guard length == bytes else { return "xpc_shmem_map length=\(length) expected=\(bytes)" }
        let mapped = footprint()
        let mappedRegion = region(mapping)
        let isolated = pages(mapping, equal: 0x31)
        let readAll = footprint()
        mapping.storeBytes(of: UInt8(0x53), as: UInt8.self)
        let firstWrite = footprint()
        write(mapping, 0x53)
        return
            "pid=\(kernelPID()) length=\(length) snapshotIsolated=\(isolated) before[\(before)] mapped[\(mapped)] readAll[\(readAll)] firstWrite[\(firstWrite)] allWrites[\(footprint())]"
            + " mappedRegion[\(mappedRegion)] writtenRegion[\(region(mapping))]"
    }
}
