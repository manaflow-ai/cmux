public import Foundation
import CmuxNextCompat
import Darwin

/// A child's stdout or stderr through a pipe, drained on its own thread while the child writes, so a chatty child
/// cannot fill the pipe and stall. No file is made: an unlinked temp file per stream per child was a new path under
/// `/var/folders` for every child the app started (`cmux-next-proc.*`, `cmux-machine-io.*`: 400+ a minute while Cloud
/// calls ran), each one recorded by fseventsd, which then ran at 100% CPU (2026-11-30).
///
/// The drain ends at end of file, or once the child has exited (``exited()``) and the pipe has stayed silent for
/// ``exitGrace``: a grandchild that kept the descriptor (an agent started from a shell rc file) cannot hold it open.
/// `tailBytes` keeps only the last bytes (a CLI's final reply after its progress lines); `onLine` gets each line as
/// it is written, the last one (no newline) at the end; `onWrite` runs for each read (a progress event).
public final class PipeOutput: Sendable {
    private struct State {
        var data = Data()
        var pending: [UInt8] = []
        var writes = 0
        var exited = false
        var draining = false
        var finished = false
        var waiters: [CheckedContinuation<Data, Never>] = []
    }

    /// How long a pipe whose child exited may stay silent before the drain stops.
    public static let exitGrace: Duration = .seconds(1)
    /// Longest line handed to `onLine`; a longer one is cut there (progress lines are short).
    static let maxLine = 64 * 1024

    /// The child's end (`Process.standardOutput` / `standardError`); ours is closed at ``launched()``.
    public let writer: FileHandle
    private let reader: Int32
    private let tailBytes: Int?
    private let onLine: (@Sendable (String) -> Void)?
    private let onWrite: (@Sendable () -> Void)?
    private let label: String
    private let state = Mutex(State())

    public init(tailBytes: Int? = nil, label: String = "cmux.process.output",
                onLine: (@Sendable (String) -> Void)? = nil, onWrite: (@Sendable () -> Void)? = nil) throws {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { throw DaemonError.launchFailed("pipe: \(String(cString: strerror(errno)))") }
        // Close-on-exec on both ends: no other child this app starts inherits a copy (Process dup2s the write end into
        // this child, which clears the flag there only); another holder would only delay the end of file.
        for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        reader = fds[0]
        writer = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
        self.tailBytes = tailBytes.map { max(0, $0) }
        self.onLine = onLine
        self.onWrite = onWrite
        self.label = label
    }

    /// The child started and holds its copy: ours closes (its exit is then the end of file) and the drain starts.
    public func launched() {
        try? writer.close()
        let first = state.withLock { state -> Bool in
            guard !state.draining, !state.finished else { return false }
            state.draining = true
            return true
        }
        guard first else { return }
        let drain = Thread { [self] in
            // concurrency-allow: a child's output drain on its own thread; ends at EOF or exitGrace after the exit
            self.drain()
        }
        drain.name = label
        drain.start()
    }

    /// The run ended without reading this (no child started, or it threw after the launch). Before ``launched()``:
    /// the pipe closes and ``contents()`` answers nothing at once. After it the drain owns the read end and stops as
    /// after an exit (the descriptor is never closed under it).
    public func abandon() {
        try? writer.close()
        let waiters = state.withLock { state -> [CheckedContinuation<Data, Never>] in
            if state.draining { state.exited = true; return [] }
            guard !state.finished else { return [] }
            state.finished = true
            close(reader)
            defer { state.waiters = [] }
            return state.waiters
        }
        waiters.forEach { $0.resume(returning: Data()) }
    }

    /// The child exited: once the pipe stays silent for ``exitGrace`` the drain stops.
    public func exited() { state.withLock { $0.exited = true } }

    /// Reads (one per drained chunk) so far: a progress counter.
    public var writes: Int { state.withLock { $0.writes } }

    private func drain() {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var watched = pollfd(fd: reader, events: Int16(truncatingIfNeeded: POLLIN), revents: 0)
        let graceMs = Int32(clamping: Self.exitGrace.components.seconds * 1_000)
        // wakeup-allow: blocks in poll for readable output; ends at EOF, a fatal error, or exitGrace of silence after exit
        while true {
            watched.revents = 0
            // concurrency-allow: blocks only this drain thread, at most exitGrace at a time
            let ready = poll(&watched, 1, graceMs)
            if ready < 0 { if errno == EINTR { continue } else { break } }
            if ready == 0 { if state.withLock({ $0.exited }) { break } else { continue } }
            let count = buffer.withUnsafeMutableBytes { read(reader, $0.baseAddress, $0.count) }
            if count < 0 { if errno == EINTR || errno == EAGAIN { continue } else { break } }
            if count == 0 { break }
            let lines = append(buffer.prefix(count))
            onWrite?()
            if let onLine { lines.forEach(onLine) }
        }
        let (waiters, data, last) = state.withLock { state -> ([CheckedContinuation<Data, Never>], Data, String?) in
            state.finished = true
            close(reader)
            let last = state.pending.isEmpty ? nil : String(decoding: state.pending, as: UTF8.self)
            state.pending = []
            defer { state.waiters = [] }
            return (state.waiters, Self.tail(state.data, tailBytes), last)
        }
        if let onLine, let last { onLine(last) }
        waiters.forEach { $0.resume(returning: data) }
    }

    /// Keeps the bytes (bounded by `tailBytes`) and answers the whole lines they end.
    private func append(_ bytes: ArraySlice<UInt8>) -> [String] {
        state.withLock { state in
            state.writes += 1
            state.data.append(contentsOf: bytes)
            if let tailBytes, state.data.count > max(2 * tailBytes, 64 * 1024) { state.data = Data(state.data.suffix(tailBytes)) }
            guard onLine != nil else { return [] }
            var lines: [String] = []
            for byte in bytes {
                if byte == UInt8(ascii: "\n") {
                    lines.append(String(decoding: state.pending, as: UTF8.self))
                    state.pending.removeAll(keepingCapacity: true)
                } else if state.pending.count < Self.maxLine {
                    state.pending.append(byte)
                }
            }
            return lines
        }
    }

    static func tail(_ data: Data, _ bytes: Int?) -> Data {
        guard let bytes, data.count > bytes else { return data }
        return Data(data.suffix(bytes))
    }

    /// Everything the child wrote (its last `tailBytes`), once the drain ended: after the child's end of file, or
    /// ``exitGrace`` of silence after ``exited()``. Last lines reach `onLine` before this answers.
    public func contents() async -> Data {
        await withCheckedContinuation { continuation in
            let data: Data? = state.withLock { state in
                if state.finished { return Self.tail(state.data, tailBytes) }
                state.waiters.append(continuation)
                return nil
            }
            if let data { continuation.resume(returning: data) }
        }
    }
}
