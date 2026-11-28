// SPDX-License-Identifier: 0BSD
import Darwin
import Foundation

// An unadmitted connection must never produce an observation acknowledgement.
// No process is launched and the app's terminal service is never called.
@main
struct WorkerObserverCheck {
    static func main() {
        let delayed = CommandLine.arguments.dropFirst().first == "delay"
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let listener = NSXPCListener.anonymous()
            let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
            let invalid = herdrExtensionObserve(connection, 0)
            let unknown = herdrExtensionObserve(connection, getpid())
            guard invalid == EINVAL, unknown == (delayed ? ETIMEDOUT : ESRCH) else {
                FileHandle.standardError.write(Data("unexpected observer result: \(invalid)/\(unknown)\n".utf8))
                _Exit(1)
            }
            let marker = delayed ? "process-worker-observer-deadline-ok" : "process-worker-observer-ok"
            FileHandle.standardOutput.write(Data("\(marker)\n".utf8))
            // The linked ios_system interposes exit and _exit as thread exit.
            if delayed { finished.signal() } else { _Exit(0) }
        }
        if delayed {
            // Reproduce a busy main actor, without changing the observer code.
            _Exit(finished.wait(timeout: .now() + 5) == .success ? 0 : 2)
        }
        dispatchMain()
    }
}
