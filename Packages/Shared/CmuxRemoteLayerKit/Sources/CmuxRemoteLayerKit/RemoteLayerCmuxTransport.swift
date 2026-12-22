import Darwin
import Foundation
import os

/// How ``RemoteLayerCmux`` reaches cmux: one JSON line per request on cmux's control socket, and the `cmux` command
/// line as a child process. Everything here blocks, so it runs off the main thread (``offMain(_:)``).
enum RemoteLayerCmuxTransport {
    /// The longest reply or event line taken: longer is refused, not buffered without end.
    static let maxLine = 16 * 1024 * 1024

    /// Runs blocking `work` on a background queue and returns what it returns.
    static func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result(catching: work))
            }
        }
    }

    // MARK: The control socket

    /// One request and its reply on a connection of its own. `interrupt` can end it early (task cancellation).
    static func request(socket path: String, id: Int, method: String, params: [String: CmuxJSON], interrupt: Interrupt) throws -> CmuxJSON {
        let fd = try connect(to: path)
        interrupt.attach(fd)
        defer {
            interrupt.detach()
            Darwin.close(fd)
        }
        var answer: Data?
        do {
            try send(fd, id: id, method: method, params: params)
            var reader = LineReader(fd: fd)
            answer = try reader.next()
        } catch {
            // A cancelled call's socket was shut down under it: that is a cancellation, not cmux being away.
            if interrupt.isInterrupted { throw CancellationError() }
            throw error
        }
        guard let line = answer else {
            if interrupt.isInterrupted { throw CancellationError() }
            throw CmuxError(code: "unavailable", message: "cmux closed the connection without an answer")
        }
        return try result(of: line)
    }

    /// A connected Unix stream socket to `path`, or `unavailable`.
    static func connect(to path: String) throws -> Int32 {
        let bytes = Array(path.utf8)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard !bytes.isEmpty, bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw CmuxError(code: "unavailable", message: "cmux's control socket path is not usable: \(path)")
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw CmuxError(code: "unavailable", message: "no socket: errno \(errno)")
        }
        // A write to a socket cmux closed fails with an error here, never a SIGPIPE that would end the app.
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            let reason = errno
            Darwin.close(fd)
            throw CmuxError(code: "unavailable", message: "cannot reach cmux's control socket at \(path): errno \(reason)")
        }
        return fd
    }

    /// Writes one request line: `{"id":N,"method":METHOD,"params":{...}}`.
    static func send(_ fd: Int32, id: Int, method: String, params: [String: CmuxJSON]) throws {
        let request: CmuxJSON = .object(["id": .number(Double(id)), "method": .string(method), "params": .object(params)])
        var bytes = Array(request.jsonText.utf8)
        bytes.append(0x0A)
        var sent = 0
        while sent < bytes.count {
            let count = bytes[sent...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                sent += count
            } else if count < 0, errno == EINTR {
                continue
            } else {
                throw CmuxError(code: "unavailable", message: "cmux closed the connection: errno \(errno)")
            }
        }
    }

    /// What a reply line means: the `result` of `{"ok":true}`, or the error of `{"ok":false}` thrown. A line that is
    /// not a JSON object is the socket refusing the caller in plain text (`ERROR: Access denied ...`).
    static func result(of line: Data) throws -> CmuxJSON {
        if let refusal = failure(in: line) { throw refusal }
        return CmuxJSON(json: line)?["result"] ?? .null
    }

    /// The error a line carries: a refusal in plain text, an `ok: false` reply, or a reply without `ok`. Nil for a
    /// line that is a JSON object and not a failed reply (an `ok: true` reply, an event).
    static func failure(in line: Data, replyExpected: Bool = true) -> CmuxError? {
        guard let reply = CmuxJSON(json: line), case .object = reply else {
            let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return CmuxError(code: "helper_access", message: text.isEmpty ? "cmux refused the connection" : text)
        }
        guard let ok = reply["ok"].boolValue else {
            return replyExpected ? CmuxError(code: "unavailable", message: "cmux's answer was not a reply: \(reply.jsonText.prefix(200))") : nil
        }
        if ok { return nil }
        let error = reply["error"]
        return CmuxError(code: error["code"].stringValue ?? "failed",
                         message: error["message"].stringValue ?? error.stringValue ?? "cmux gave no reason")
    }

    /// Reads a socket line by line, blocking.
    struct LineReader {
        let fd: Int32
        private var buffer = Data()
        /// Bytes of `buffer` already searched for a newline, so a long line is scanned once.
        private var scanned = 0

        init(fd: Int32) {
            self.fd = fd
        }

        /// The next line without its newline; nil at the end of the stream (a last line without a newline is returned
        /// first). Empty lines are skipped.
        mutating func next() throws -> Data? {
            while true { // ends at a line, the end of the stream or an error: each pass blocks in read
                if let newline = buffer[(buffer.startIndex + scanned)...].firstIndex(of: 0x0A) {
                    let line = Data(buffer[buffer.startIndex..<newline])
                    buffer.removeSubrange(buffer.startIndex...newline)
                    scanned = 0
                    if line.isEmpty { continue }
                    return line
                }
                scanned = buffer.count
                guard buffer.count <= RemoteLayerCmuxTransport.maxLine else {
                    throw CmuxError(code: "unavailable", message: "cmux sent a line longer than \(RemoteLayerCmuxTransport.maxLine) bytes")
                }
                var chunk = [UInt8](repeating: 0, count: 64 * 1024)
                let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if count > 0 {
                    buffer.append(contentsOf: chunk[0..<count])
                } else if count < 0, errno == EINTR {
                    continue
                } else {
                    guard !buffer.isEmpty else { return nil }
                    let rest = buffer
                    buffer = Data()
                    scanned = 0
                    return rest
                }
            }
        }
    }

    /// Ends a blocking request or a running command from another thread: a cancelled task, an ended stream.
    final class Interrupt: Sendable {
        private struct State {
            var fd: Int32?
            var process: Process?
            var interrupted = false
        }

        // `Process` is not Sendable; it is only ever touched under this lock.
        private let state = OSAllocatedUnfairLock<State>(uncheckedState: State())

        var isInterrupted: Bool {
            state.withLockUnchecked { $0.interrupted }
        }

        /// The descriptor to shut down on ``interrupt()``. Already interrupted: shut down at once.
        func attach(_ fd: Int32) {
            state.withLockUnchecked { state in
                state.fd = fd
                if state.interrupted { _ = Darwin.shutdown(fd, SHUT_RDWR) }
            }
        }

        /// The descriptor is about to close: it is no longer this one's to shut down.
        func detach() {
            state.withLockUnchecked { state in
                state.fd = nil
                state.process = nil
            }
        }

        /// The child to terminate on ``interrupt()``. Already interrupted: terminated at once.
        func attach(_ process: Process) {
            state.withLockUnchecked { state in
                state.process = process
                if state.interrupted, process.isRunning { process.terminate() }
            }
        }

        func interrupt() {
            state.withLockUnchecked { state in
                state.interrupted = true
                if let fd = state.fd { _ = Darwin.shutdown(fd, SHUT_RDWR) }
                if let process = state.process, process.isRunning { process.terminate() }
            }
        }
    }

    // MARK: The command line

    /// Runs `cli` with `arguments` and waits for it: its standard output when it exits with status 0, else a
    /// ``CmuxError`` from what it printed.
    static func run(cli: String, arguments: [String], environment: [String: String], interrupt: Interrupt) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: cli)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        do {
            try process.run()
        } catch {
            throw CmuxError(code: "unavailable", message: "cannot run cmux's command line at \(cli): \(error.localizedDescription)")
        }
        interrupt.attach(process)
        defer { interrupt.detach() }
        // Both pipes are read to their ends at once: a child that fills one while the other is being read would wait
        // forever.
        let errorText = OSAllocatedUnfairLock<Data>(initialState: Data())
        let errorsRead = DispatchSemaphore(value: 0)
        let errorDescriptor = errors.fileHandleForReading.fileDescriptor
        DispatchQueue.global(qos: .userInitiated).async {
            let data = readToEnd(errorDescriptor)
            errorText.withLock { $0 = data }
            errorsRead.signal()
        }
        let outputData = readToEnd(output.fileHandleForReading.fileDescriptor)
        errorsRead.wait()
        process.waitUntilExit()
        if interrupt.isInterrupted { throw CancellationError() }
        let stdout = String(decoding: outputData, as: UTF8.self)
        guard process.terminationStatus == 0, process.terminationReason == .exit else {
            let stderr = String(decoding: errorText.withLock { $0 }, as: UTF8.self)
            throw failure(stdout: stdout, stderr: stderr, status: process.terminationStatus)
        }
        return stdout
    }

    /// Everything a descriptor gives until its end (the pipe's writers all closed it).
    static func readToEnd(_ fd: Int32) -> Data {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true { // ends at the end of the pipe or an error: each pass blocks in read
            let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                data.append(contentsOf: chunk[0..<count])
            } else if count < 0, errno == EINTR {
                continue
            } else {
                return data
            }
        }
    }

    /// The error of a command that exited non-zero: its message is what it printed to standard error (else to standard
    /// output), its code the one that text names, else `failed`.
    static func failure(stdout: String, stderr: String, status: Int32) -> CmuxError {
        let errorText = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let outputText = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = !errorText.isEmpty ? errorText : !outputText.isEmpty ? outputText : "cmux exited with status \(status)"
        let named = code(in: errorText) ?? code(in: outputText) ?? "failed"
        return CmuxError(code: named, message: message)
    }

    /// The error code a command's output names: the `code` of a JSON error object (the whole text or one of its
    /// lines), else one of the codes cmux uses for helpers when the text holds it as a word.
    static func code(in text: String) -> String? {
        guard !text.isEmpty else { return nil }
        var candidates = [text]
        candidates.append(contentsOf: text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("{") })
        for candidate in candidates {
            guard let value = CmuxJSON(json: Data(candidate.utf8)), case .object = value else { continue }
            if let code = value["error"]["code"].stringValue ?? value["code"].stringValue { return code }
        }
        let words = Set(text.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_") }).map(String.init))
        if let known = ["helper_access", "person_only", "unavailable"].first(where: { words.contains($0) }) { return known }
        if text.contains("Access denied") { return "helper_access" }
        return nil
    }
}
