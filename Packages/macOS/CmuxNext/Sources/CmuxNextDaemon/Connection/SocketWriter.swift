import Darwin
import Foundation
import CmuxNextCompat

/// Writes to a connected socket without ever blocking the caller
/// (architecture.md 5a). Callers are actors on the cooperative pool; a
/// blocking `write` there parked a pool thread for as long as the daemon did
/// not read its socket (a Unix socket buffers only a few KB, so a burst of
/// commands to a busy daemon filled it).
///
/// `write` appends to a bounded outbox and returns at once; one private
/// serial queue drains the outbox in call order. Only that queue's thread
/// ever waits on the socket. Past `limit` queued bytes `write` fails with a
/// description instead of buffering without bound. (`MSG_DONTWAIT` is not
/// honored for Unix stream sockets on macOS, and making the descriptor
/// nonblocking would break the transport's blocking reader thread.)
final class SocketWriter: Sendable {
    private struct State {
        var pending = Data()
        var draining = false
        var closed = false
        var failure: SocketWriteFailure?
    }

    private let fd: Int32
    private let limit: Int
    private let queue: DispatchQueue
    private let state = Mutex(State())
    /// Called on the writer's queue after each slice reaches the socket (``TransportProgress``).
    private let onProgress: (@Sendable () -> Void)?

    /// The most bytes one `send` takes, so a large line reports its progress as it goes.
    static let sliceBytes = 256 << 10

    init(fd: Int32, label: String, limit: Int = 64 << 20, onProgress: (@Sendable () -> Void)? = nil) {
        self.fd = fd
        self.limit = limit
        self.onProgress = onProgress
        self.queue = DispatchQueue(label: label, qos: .userInteractive)
        // A write to a closed peer must fail with EPIPE, not raise SIGPIPE
        // (whose default action ends the process), whatever the caller set.
        // The option fails (EINVAL) once the peer is gone, so writes also
        // pass MSG_NOSIGNAL.
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Appends `bytes` after everything written before. Returns an error
    /// description when the socket failed, closed, or the backlog passed the limit.
    func write(_ bytes: Data) -> SocketWriteFailure? {
        let (error, startDrain) = state.withLock { state -> (SocketWriteFailure?, Bool) in
            if let failure = state.failure { return (failure, false) }
            guard !state.closed else { return (.closed, false) }
            guard state.pending.count + bytes.count <= limit else {
                return (.backlog(queued: state.pending.count), false)
            }
            state.pending.append(bytes)
            guard !state.draining else { return (nil, false) }
            state.draining = true
            return (nil, true)
        }
        if startDrain { queue.async { [self] in drain() } }
        return error
    }

    /// Bytes waiting for the socket (diagnostics, tests).
    var queuedBytes: Int { state.withLock { $0.pending.count } }

    /// Stops writing; queued bytes are dropped. The owner shuts the
    /// descriptor down, which also ends a write in progress.
    func close() {
        state.withLock { state in
            state.closed = true
            state.pending = Data()
        }
    }

    // MARK: - Private (serial queue)

    private func drain() {
        // wakeup-allow: drains queued bytes and stops when the queue is empty, closed, or a write fails or makes no progress
        while true {
            let chunk = state.withLock { state -> Data? in
                guard !state.closed, !state.pending.isEmpty else {
                    state.draining = false
                    return nil
                }
                defer { state.pending = Data() }
                return state.pending
            }
            guard let chunk else { return }
            if let failure = Self.writeAll(chunk, fd: fd, onProgress: onProgress) {
                state.withLock { state in
                    state.failure = failure
                    state.pending = Data()
                    state.draining = false
                }
                return
            }
        }
    }

    static func writeAll(_ bytes: Data, fd: Int32, onProgress: (@Sendable () -> Void)? = nil) -> SocketWriteFailure? {
        bytes.withUnsafeBytes { raw -> SocketWriteFailure? in
            guard var pointer = raw.baseAddress else { return nil }
            var remaining = raw.count
            while remaining > 0 {
                // concurrency-allow: runs only on this writer's private serial queue, never the main thread or the cooperative pool.
                let written = Darwin.send(fd, pointer, min(remaining, sliceBytes), MSG_NOSIGNAL)
                if written < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    return code == EPIPE || code == ECONNRESET ? .peerClosed : .errno(code)
                }
                // A blocking write returns 0 only when it cannot progress;
                // retrying would loop without writing anything.
                if written == 0 { return .noProgress }
                remaining -= written
                pointer += written
                onProgress?()
            }
            return nil
        }
    }
}

/// Why `SocketWriter.write` failed.
enum SocketWriteFailure: Error, Equatable, Sendable, CustomStringConvertible {
    /// The other end closed the connection (EPIPE, ECONNRESET).
    case peerClosed
    /// The owner closed the writer.
    case closed
    /// The peer stopped reading and the backlog passed the limit.
    case backlog(queued: Int)
    /// A blocking write returned 0 (no progress).
    case noProgress
    case errno(Int32)

    var description: String {
        switch self {
        case .peerClosed: "peer closed the socket"
        case .closed: "socket closed"
        case .backlog(let queued): "cmux-tui is not reading its socket (\(queued) bytes queued)"
        case .noProgress: "write: no progress"
        case .errno(let code): "write: \(String(cString: strerror(code)))"
        }
    }
}
