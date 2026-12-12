import Darwin
import Foundation

/// Safety: the cancellation handler requires a `Sendable` capture, and this wrapper
/// stores immutable Foundation handles only to send idempotent terminate/close calls.
final class RemoteTmuxProcessCancellation: @unchecked Sendable {
    private let process: Process
    private let stdout: FileHandle
    private let stderr: FileHandle

    init(process: Process, stdout: FileHandle, stderr: FileHandle) {
        self.process = process
        self.stdout = stdout
        self.stderr = stderr
    }

    func cancel() {
        let processIdentifier = process.processIdentifier
        if process.isRunning, processIdentifier > 1 {
            process.terminate()
            // Quit owns a hard deadline. OpenSSH normally exits on SIGTERM,
            // but a wedged executable or test double may ignore it.
            _ = Darwin.kill(processIdentifier, SIGKILL)
        }
        try? stdout.close()
        try? stderr.close()
    }
}

/// A pipe whose read end a blocked output drain polls next to its output, so a caller can wake the
/// drain without closing a descriptor another thread is reading.
///
/// Safety: the descriptors are fixed at init, `signal` only writes, and `close` runs once the
/// drains that poll `readFD` have returned.
final class RemoteTmuxDrainWake: @unchecked Sendable {
    /// -1 when the pipe could not be made; `poll` skips a negative descriptor, so the drain then
    /// waits for EOF as it did before.
    let readFD: Int32
    private let writeFD: Int32

    init() {
        var fds: [Int32] = [-1, -1]
        if pipe(&fds) == 0 {
            readFD = fds[0]
            writeFD = fds[1]
        } else {
            readFD = -1
            writeFD = -1
        }
    }

    func signal() {
        guard writeFD >= 0 else { return }
        var byte: UInt8 = 1
        _ = write(writeFD, &byte, 1)
    }

    func close() {
        if readFD >= 0 { Darwin.close(readFD) }
        if writeFD >= 0 { Darwin.close(writeFD) }
    }
}
