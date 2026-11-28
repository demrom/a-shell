// SPDX-License-Identifier: 0BSD
// Fixture producer: unwind the real guest and write the engine envelope before rewind.
import CryptoKit
import Foundation
@_spi(WASIPlatform) import WasmKit

private enum Fixture: Error { case invalid }
private final class Host {
    var frame: [UInt32] = []

    func imports(_ store: Store) -> Imports {
        [
            "wasi_snapshot_preview1": [
                "proc_exit": Function(store: store, parameters: [.i32], results: []) { _, _ in throw Fixture.invalid },
                "fd_write": Function(store: store, parameters: [.i32, .i32, .i32, .i32], results: [.i32]) { _, _ in throw Fixture.invalid },
            ],
            "ashell_v1": ["process_fork": Function(store: store, parameters: [.i32, .i32], results: [.i32]) { caller, args in
                guard let instance = caller.instance, self.frame.isEmpty,
                      let memory = instance.exports[memory: "memory"],
                      let stack = instance.exports[global: "__stack_pointer"],
                      let unwind = instance.exports[function: "asyncify_start_unwind"] else { throw Fixture.invalid }
                let data = args[0].i32, length = args[1].i32
                guard data == 64, length == 65544 else { throw Fixture.invalid }
                self.frame = [data, length, stack.value.i32]
                memory.withUnsafeMutableBufferPointer(offset: UInt(data), count: 8) { bytes in
                    bytes.storeBytes(of: (data + 8).littleEndian, as: UInt32.self)
                    bytes.storeBytes(of: (data + length).littleEndian, toByteOffset: 4, as: UInt32.self)
                }
                try unwind.invoke([.i32(data)])
                return [.i32(0)]
            }],
        ]
    }
}

private func writeSnapshot() throws {
    let arguments = CommandLine.arguments
    let bytes = try Data(contentsOf: URL(fileURLWithPath: arguments[1]))
    let digest = Array(SHA256.hash(data: bytes))
    let module = try parseWasm(bytes: Array(bytes))
    let store = Store(engine: Engine()), host = Host()
    let instance = try module.instantiate(store: store, imports: host.imports(store))
    guard let startup = instance.exports[function: "__ashell_fork_v1_start"],
          let entry = instance.exports[function: "_start"],
          let state = instance.exports[function: "asyncify_get_state"],
          let stop = instance.exports[function: "asyncify_stop_unwind"] else { throw Fixture.invalid }
    try startup.invoke()
    try entry.invoke()
    guard host.frame.count == 3, try state.invoke() == [.i32(1)] else { throw Fixture.invalid }
    try stop.invoke()
    let snapshot = try instance.captureIndexedForkStore(imageSHA256: digest)
    try snapshot.validateAsyncifyRewind(data: host.frame[0], length: host.frame[1], stackPointer: host.frame[2])
    var envelope = Data("ASW1".utf8)
    for value in host.frame {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { envelope.append(contentsOf: $0) }
    }
    envelope.append(contentsOf: snapshot.encode())
    try envelope.write(to: URL(fileURLWithPath: arguments[2]))
    // Flip the first digest byte, leaving shape and frame otherwise intact.
    envelope[24] ^= 0xff
    try envelope.write(to: URL(fileURLWithPath: arguments[3]))
}

try writeSnapshot()
