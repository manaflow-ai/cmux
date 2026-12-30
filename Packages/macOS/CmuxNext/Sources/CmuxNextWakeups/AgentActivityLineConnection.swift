import Darwin
import os
public import Foundation
public import CmuxNextCompat

/// A line-delimited JSON connection to a Unix socket (the CUA host's
/// framing). All socket I/O runs on one private serial queue; callbacks run
/// there and callers hop to their own actor.
///
/// The server check runs on the connection this class writes on (cx-l2ai):
/// connect, read the peer's uid on that descriptor (`LOCAL_PEERCRED`), then
/// send. A separate probe followed by a second connect let a same-uid process
/// swap the socket between the two, and the first frame (with its token)
/// would reach it.
public nonisolated final class AgentActivityLineConnection: Sendable {
    public enum LineError: Error, Equatable, Sendable, CustomStringConvertible {
        case timedOut
        case closed
        public var description: String { self == .timedOut ? "timedOut" : "closed" }
    }

    private struct State {
        var descriptor: Int32 = -1
        var source: (any DispatchSourceRead)?
        var buffer = Data()
        var onLine: (@Sendable (Data) -> Void)?
        var onBytes: (@Sendable (Data) -> Void)?
        var rawMode = false
        var rawReadSuspended = false
        var onClose: (@Sendable () -> Void)?
        var closed = false
        /// Called once by `expire()` (a one-shot request's deadline).
        var onExpire: (@Sendable () -> Void)?
        /// POSIX errno if `connect(2)` itself failed (nil when connected or cancelled before connect).
        var connectError: Int32?
    }

    private let queue = DispatchQueue(label: "cmux.agent-activity.socket")
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-activity.socket")
    private let state = Mutex(State())
    /// Largest line accepted (a full frame is base64 PNG).
    static let maxLine = 64 * 1024 * 1024
    /// The longest one send may block on a peer that does not read.
    static let sendTimeout = timeval(tv_sec: 10, tv_usec: 0)

    /// Whether the socket's server, read on this connection, may get the
    /// first frame (nil: no check). The activity clients pass a check that the
    /// server is this user's process, so another user's never receives a token.
    let acceptsServer: (@Sendable (UnixSocketPeer) -> Bool)?
    let path: String
    /// The most one read takes (1 MiB unless the caller passes less): a raw consumer holds at most
    /// one read it has not acknowledged.
    let readLimit: Int

    /// POSIX errno from a failed `connect(2)` attempt (e.g. `ECONNREFUSED` on a stale socket), nil if connected.
    public var connectError: Int32? { state.withLock(\.connectError) }

    public init(path: String, acceptsServer: (@Sendable (UnixSocketPeer) -> Bool)? = nil, readLimit: Int = 1 << 20) {
        self.path = path
        self.acceptsServer = acceptsServer
        self.readLimit = max(1, min(readLimit, 1 << 20))
    }

    public func start(send: Data, onLine: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable () -> Void) {
        queue.async { [self] in startConnected(send: send, raw: false, onLine: onLine, onBytes: nil, onClose: onClose) }
    }

    /// Fails a one-shot request at its deadline.
    func expire() {
        queue.async { [self] in
            let callback: (@Sendable () -> Void)? = state.withLock { s in
                let cb = s.onExpire
                s.onExpire = nil
                s.onClose = nil
                s.onLine = nil
                s.onBytes = nil
                return cb
            }
            finish()
            callback?()
        }
    }

    /// Starts the same serial socket connection without line framing. Bytes are delivered
    /// in receive chunks on the connection queue; callers that need backpressure stop taking
    /// chunks until their pending batch is drained. Existing `start` callers retain line mode.
    public func startBytes(send: Data, onBytes: @escaping @Sendable (Data) -> Void,
                           onClose: @escaping @Sendable () -> Void) {
        queue.async { [self] in startConnected(send: send, raw: true, onLine: nil, onBytes: onBytes, onClose: onClose) }
    }

    private func startConnected(send: Data, raw: Bool,
                                onLine: (@Sendable (Data) -> Void)?,
                                onBytes: (@Sendable (Data) -> Void)?,
                                onClose: @escaping @Sendable () -> Void) {
        // A cancel queued before this block already finished the connection; connecting now would leak the fd.
        let armed = state.withLock { s -> Bool in
            guard !s.closed else { return false }
            s.onLine = onLine
            s.onBytes = onBytes
            s.rawMode = raw
            s.rawReadSuspended = false
            s.onClose = onClose
            return true
        }
        guard armed else { return }
        let attempt = Self.connectDescriptor(path: path)
        guard let fd = attempt.fd else {
            state.withLock { $0.connectError = attempt.errno }
            return finish()
        }
        // Check the peer on this same descriptor before sending its first byte.
        if let acceptsServer {
            let peer = UnixSocketPeer(descriptor: fd)
            guard let peer, acceptsServer(peer) else {
                Self.logger.error("CUA socket \(self.path, privacy: .public): server \(peer?.executablePath ?? "unknown", privacy: .public) is not an accepted server; nothing sent")
                Darwin.close(fd)
                return finish()
            }
        }
        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        reader.setEventHandler { [weak self] in self?.readable() }
        reader.setCancelHandler { Darwin.close(fd) }
        let installed = state.withLock { s -> Bool in
            guard !s.closed else { return false }
            s.descriptor = fd
            s.source = reader
            return true
        }
        guard installed else {
            reader.cancel()
            return
        }
        reader.resume()
        write(send)
    }

    /// Resumes a raw-byte connection after its consumer has delivered the current batch.
    public func resumeBytes() {
        queue.async { [self] in
            state.withLock { s in
                guard s.rawMode, !s.closed, s.rawReadSuspended else { return }
                s.rawReadSuspended = false
                s.source?.resume()
            }
        }
    }

    /// Sends another JSON-lines request on a live long-lived connection.
    public func send(_ data: Data) {
        queue.async { [self] in write(data) }
    }

    /// Sends the request `encode` makes, encoded on this connection's serial queue (not the caller's
    /// thread), in order with every other send; nil sends nothing.
    public func send(_ encode: @escaping @Sendable () -> Data?) {
        queue.async { [self] in if let data = encode() { write(data) } }
    }

    public func cancel() {
        queue.async { [self] in
            state.withLock { s in
                s.onClose = nil
                s.onLine = nil
                s.onBytes = nil
            }
            finish()
        }
    }

    private func write(_ data: Data) {
        let fd = state.withLock { s -> Int32 in (!s.closed && s.descriptor >= 0) ? s.descriptor : -1 }
        guard fd >= 0 else { return }
        var offset = 0
        while offset < data.count {
            let sent = data.withUnsafeBytes { bytes -> Int in
                guard let base = bytes.baseAddress else { return -1 }
                return Darwin.send(fd, base + offset, data.count - offset, 0)
            }
            if sent < 0, errno == EINTR { continue }
            guard sent > 0 else { return finish() }
            offset += sent
        }
    }

    private func readable() {
        let fd = state.withLock { s -> Int32 in (!s.closed && s.descriptor >= 0) ? s.descriptor : -1 }
        guard fd >= 0 else { return }
        var chunk = [UInt8](repeating: 0, count: readLimit)
        let count = Darwin.recv(fd, &chunk, chunk.count, 0)
        guard count > 0 else {
            if count < 0, errno == EINTR || errno == EAGAIN { return }
            return finish()
        }
        let bytes = Data(chunk[0..<count])
        let rawHandler: (@Sendable (Data) -> Void)? = state.withLock { s in
            guard s.rawMode else { return nil }
            // A raw consumer must acknowledge this chunk before the next read.
            // `recv` is capped at `readLimit` (1 MiB at most), so one suspended chunk is the byte queue cap.
            s.source?.suspend()
            s.rawReadSuspended = true
            return s.onBytes
        }
        if let rawHandler {
            rawHandler(bytes)
            return
        }
        if state.withLock({ $0.rawMode }) { return }
        consumeLines(bytes)
    }

    private func consumeLines(_ data: Data) {
        let (lines, onLine, overflow) = state.withLock { s -> ([Data], (@Sendable (Data) -> Void)?, Bool) in
            // Only the new bytes can hold a newline: the rest was scanned already.
            var scan = s.buffer.endIndex
            s.buffer.append(data)
            // One pass and one removal per chunk: removing each line from the front
            // moved the rest of the buffer once per line (quadratic in a large chunk).
            var start = s.buffer.startIndex
            var ready: [Data] = []
            while let newline = s.buffer[scan...].firstIndex(of: 0x0A) {
                if newline > start { ready.append(Data(s.buffer[start..<newline])) }
                start = s.buffer.index(after: newline)
                scan = start
            }
            if start > s.buffer.startIndex { s.buffer.removeSubrange(s.buffer.startIndex..<start) }
            let over = s.buffer.count > Self.maxLine
            if over { s.buffer.removeAll() }
            return (ready, s.onLine, over)
        }
        if let onLine { for line in lines { onLine(line) } }
        if overflow { finish() }
    }

    private func finish() {
        let closeCallback: (@Sendable () -> Void)? = state.withLock { s in
            guard !s.closed else { return nil }
            s.closed = true
            // The read source closes the descriptor in its cancel handler, after
            // the source let go of it: closing here could close a descriptor
            // number that another connection already reused. Without a source
            // (a refused or failed start) this closes it.
            if let source = s.source {
                if s.rawReadSuspended {
                    s.rawReadSuspended = false
                    source.resume()
                }
                source.cancel()
                s.source = nil
            } else if s.descriptor >= 0 {
                Darwin.close(s.descriptor)
            }
            s.descriptor = -1
            let callback = s.onClose
            s.onClose = nil
            s.onLine = nil
            s.onBytes = nil
            s.rawMode = false
            s.rawReadSuspended = false
            return callback
        }
        closeCallback?()
    }

    /// A connected unix socket to `path` (blocking, no SIGPIPE, close-on-exec,
    /// a bounded send), or nil when none answers. A local connect is answered
    /// at once.
    static func connect(path: String) -> Int32? { connectDescriptor(path: path).fd }

    private static func connectDescriptor(path: String) -> (fd: Int32?, errno: Int32) {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else { return (nil, ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8)
            buffer[path.utf8.count] = 0
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return (nil, errno) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var timeout = sendTimeout
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                // concurrency-allow: a local unix socket connect on the connection's own queue, answered at once
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            let err = errno
            close(fd)
            return (nil, err)
        }
        return (fd, 0)
    }

    /// Sends one request line and returns the first reply line, or throws
    /// after `deadline`.
    public static func oneShot(path: String, send: Data, deadline: Duration,
                               acceptsServer: (@Sendable (UnixSocketPeer) -> Bool)? = nil,
                               timedOutError: any Error = LineError.timedOut,
                               closedError: any Error = LineError.closed) async throws -> Data {
        let connection = AgentActivityLineConnection(path: path, acceptsServer: acceptsServer)
        let once = OnceBox()
        let cancelled = CancelBox()
        let timeout = DemandTimer(owner: "agent-activity.request-deadline")
        defer { timeout.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
                // `cancel()` drops the close callback, so a cancelled call resumes here, not at its deadline.
                let alreadyCancelled = cancelled.arm {
                    if once.claim() { continuation.resume(throwing: CancellationError()) }
                }
                if alreadyCancelled { return }
                connection.state.withLock {
                    $0.onExpire = { continuation.resume(throwing: timedOutError) }
                }
                connection.start(
                    send: send,
                    onLine: { line in
                        if once.claim() { continuation.resume(returning: line) }
                        connection.cancel()
                    },
                    onClose: {
                        if once.claim() { continuation.resume(throwing: closedError) }
                    })
                timeout.schedule(after: deadline) {
                    if once.claim() { connection.expire() }
                }
            }
        } onCancel: {
            connection.cancel()
            cancelled.fire()
        }
    }
}

/// The cancel action of one `oneShot` call. `fire` may come before `arm` (a task cancelled before
/// the call began): `arm` then runs the action at once and says so.
private nonisolated final class CancelBox: Sendable {
    /// A struct, not a tuple: `withLock` would wrap a closure held in a tuple in two more thunks per call (#40144).
    private nonisolated struct State: Sendable {
        var fired = false
        var action: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())

    func arm(_ action: @escaping @Sendable () -> Void) -> Bool {
        let fired = state.withLock { state in
            if !state.fired { state.action = action }
            return state.fired
        }
        if fired { action() }
        return fired
    }

    func fire() {
        let action = state.withLock { state in
            state.fired = true
            defer { state.action = nil }
            return state.action
        }
        action?()
    }
}

/// Resumes a continuation exactly once across racing callbacks.
private nonisolated final class OnceBox: Sendable {
    private let done = Mutex(false)

    func claim() -> Bool {
        done.withLock { done in
            if done { return false }
            done = true
            return true
        }
    }
}
