import CmuxNextWakeups
import Darwin
public import Foundation
import CmuxNextCompat

/// Why a transport stopped.
public enum TransportCloseReason: Sendable, Equatable {
    /// `close()` was called locally.
    case closedByClient
    /// The daemon sent `daemon-shutdown`, then EOF.
    case daemonShutdown
    /// EOF or a read/write error.
    case lost(String)
}

/// One JSON Lines connection to a cmux-tui Unix socket (raw protocol v12).
///
/// The app's reader pool (``LineReaderPool``, a few threads for every
/// socket) splits lines and routes them without touching any actor: responses resume their waiter by `id` (FIFO fallback for the
/// id-less `bad request` envelope, which is safe because commands start
/// serially per connection; a plain `identify` and `ping` are answered before
/// the queue, #32724, but always carry an id), and events go to `onEvent` on
/// the pool's thread, which other sockets share: a handler never blocks, it pauses (``pauseReading()``).
/// The server drops slow readers (4,096-event mailbox, 2 s write deadline),
/// so the reader never blocks on the main actor.
final class LineTransport: Sendable {
    /// `index` counts events on this transport from 1, in wire order.
    typealias EventHandler = @Sendable (_ name: String, _ line: Data, _ index: UInt64) -> Void
    typealias CloseHandler = @Sendable (TransportCloseReason) -> Void

    /// Inbound limit: the server may send up to 32 MiB (VT replay).
    static let maxLineBytes = 64 << 20
    /// The event name a `cmux.protocol/2` stream line is routed under
    /// (`DaemonEvent.decode`); the connection opens one stream, `session.events`.
    static let streamEvent = "cmux.protocol/2 stream"
    /// The event name an `attach-frames-v1` binary frame is routed under (no JSON event has it); its
    /// `line` is the whole frame, header and payload (``AttachOutputFrame``).
    static let outputFrameEvent = "attach-frames-v1 frame"

    enum Waiter {
        case reply(cmd: String, ReplySlot)
        case discard(cmd: String, onError: (@Sendable (DaemonError) -> Void)?)
        /// Its deadline passed; the late reply is dropped. The id stays in
        /// `order` so an id-less error still maps to the right request.
        case expired(cmd: String)

        var cmd: String {
            switch self {
            case .reply(let cmd, _), .discard(let cmd, _), .expired(let cmd): cmd
            }
        }
    }

    private struct State {
        var nextID: UInt64 = 1
        var pending: [UInt64: Waiter] = [:]
        /// Request ids in send order, for id-less error responses.
        var order: [UInt64] = []
        var closed: TransportCloseReason?
        var sawShutdown = false
        /// The daemon refused this connection at its connection limit (`server.busy`).
        var sawBusyRefusal = false
        /// The machine's link refused this stream (`link.refused`): its stated reason.
        var linkRefusal: String?
        /// Events routed so far; responses capture it as their barrier.
        var eventCount: UInt64 = 0
        /// Lines read so far, every kind, in socket order: the daemon counts the lines it writes the same way.
        var lineCount: UInt64 = 0
        /// The line numbers of the latest events (at most ``LineTransport/eventLineHistory``), oldest first.
        var eventLines: [UInt64] = []
        /// ``eventLines`` dropped its oldest lines: it no longer holds every event.
        var eventLinesTrimmed = false
        /// ``eventCount`` when each pending request was written: a lower bound of its barrier.
        var eventCountAtSend: [UInt64: UInt64] = [:]
        /// Gets resource API stream lines (`stream_item`, `stream_end`).
        var streamHandler: (@Sendable (_ streamID: String, _ line: Data) -> Void)?

        /// Records an event on line `line` and returns its index.
        mutating func noteEvent(line: UInt64) -> UInt64 {
            eventCount += 1
            eventLines.append(line)
            if eventLines.count > 2 * LineTransport.eventLineHistory {
                eventLines.removeFirst(eventLines.count - LineTransport.eventLineHistory)
                eventLinesTrimmed = true
            }
            return eventCount
        }

        /// The events a reply's state holds. A reply that names the lines written before its read
        /// (`linesWrittenBeforeRead`) holds only the events on those lines: the daemon writes events
        /// on another thread than replies, so one emitted after the read can come before the reply
        /// (#32408). Else every event read before the reply. Never more than ``eventCount``; when the
        /// history no longer reaches that line, the count at the request's send (every event before
        /// it was written before the daemon read the request).
        func barrier(linesWrittenBeforeRead lines: UInt64?, sentAt: UInt64?) -> UInt64 {
            guard let lines else { return eventCount }
            var later: UInt64 = 0
            for line in eventLines.reversed() {
                guard line > lines else { return eventCount - later }
                later += 1
            }
            return eventLinesTrimmed ? min(eventCount - later, sentAt ?? 0) : eventCount - later
        }

        /// Marks a pending reply expired; its command and slot, or nil when
        /// `id` is not waiting for a reply.
        mutating func expireReply(_ id: UInt64) -> (String, ReplySlot)? {
            guard case .reply(let cmd, let slot)? = pending[id] else { return nil }
            pending.updateValue(.expired(cmd: cmd), forKey: id)
            return (cmd, slot)
        }

        /// Every pending waiter, in send order.
        func waitersInSendOrder() -> [Waiter] {
            order.compactMap { pending[$0] }
        }
    }

    /// An `ok:true` response line plus its event barrier: every event with index <= `eventBarrier` was
    /// emitted before the command read its state, so a snapshot supersedes it. The daemon's own count
    /// when the reply names it (`lines_written_before_read`), else the events routed before the reply.
    struct Response: Sendable {
        var line: Data
        var eventBarrier: UInt64
    }

    /// Guards the descriptor: writes and close are serialized so a write never
    /// lands on a reused fd.
    private struct Socket {
        var fd: Int32
    }

    private let state = Mutex(State())
    private let socket: Mutex<Socket>
    /// Reads this socket among the app's others.
    private let readerPool: LineReaderPool
    /// This socket's place in ``readerPool``, once started.
    private let reading = Mutex<LineReaderHandle?>(nil)
    /// Nonblocking, ordered writes (never parks the calling actor's thread).
    private let writer: SocketWriter
    /// When bytes last moved for this connection's requests: a request's deadline is silence since then.
    let progress: TransportProgress
    let path: String
    /// The daemon-request probe this transport records into; nil: none.
    private let latency: DaemonRequestLatency?
    /// The slow request log this transport's requests are recorded in (``SlowRequestLog``); nil: none.
    let slowLog: SlowRequestLog?

    /// The bridge child of this connection (``DaemonBridge``), killed and
    /// reaped when the connection closes.
    private let child: BridgeChild?

    /// - Parameter writerLimit: The most bytes the writer queues before it refuses a write (``SocketWriter``).
    init(path: String, bridge: DaemonBridge? = nil, latency: DaemonRequestLatency? = nil, slowLog: SlowRequestLog? = nil,
         writerLimit: Int = 64 << 20, readerPool: LineReaderPool = .shared) throws(DaemonError) {
        self.readerPool = readerPool
        self.latency = latency
        self.slowLog = slowLog
        self.path = path
        let fd: Int32
        if let bridge {
            let opened = try bridge.open()
            fd = opened.fd
            child = opened.child
        } else {
            fd = try Self.connect(path)
            child = nil
        }
        socket = Mutex(Socket(fd: fd))
        let progress = TransportProgress()
        self.progress = progress
        writer = SocketWriter(fd: fd, label: "com.cmuxterm.next.daemon.write", limit: writerLimit, onProgress: { progress.note() })
    }

    private static func connect(_ path: String) throws(DaemonError) -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw .connectFailed(path: path, errno: errno) }
        // Close-on-exec: a program the app execs must not inherit a daemon connection, whose
        // peer key is this process's audit token (request-origin.md, peer key caveat).
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard pathBytes.count < capacity else {
            Darwin.close(fd)
            throw .socketPathTooLong(path)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { sunPath in
            var raw = sunPath  // the same memory; `modify` is mutating on the view
            raw.copyBytes(from: pathBytes)
            raw.modify(checked: pathBytes.count) { $0 = 0 }
        }
        address.sun_len = UInt8(clamping: MemoryLayout<sockaddr_un>.size) // 106 bytes
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            Darwin.close(fd)
            throw .connectFailed(path: path, errno: code)
        }
        return fd
    }

    deinit {
        writer.close()
        socket.withLock { socket in
            if socket.fd >= 0 {
                Darwin.close(socket.fd)
                socket.fd = -1
            }
        }
    }

    /// Starts reading the socket on the app's reader pool (``LineReaderPool``). Call once.
    func start(onEvent: @escaping EventHandler, onClose: @escaping CloseHandler) {
        let fd = socket.withLock { $0.fd }
        readerPool.register(fd: fd) { handle in
            reading.withLock { $0 = handle }
            return SocketReader(transport: self, onEvent: onEvent, onClose: onClose)
        }
    }

    /// Stops reading the socket after the lines already read, from the event handler or any thread: the
    /// socket stops draining, so a daemon that keeps writing drops this connection's slow reader. Replaces a
    /// handler that blocked its reader thread, which a pooled reader shares with other sockets.
    func pauseReading() { reading.withLock { $0 }?.pause() }

    /// Reads the socket again after ``pauseReading()``.
    func resumeReading() { reading.withLock { $0 }?.resume() }

    /// The socket's reader on the pool: splits and routes its bytes on the pool's loop thread.
    private final class SocketReader: PooledSocketReader, @unchecked Sendable {  // crash-allow: only the pool's loop thread touches it
        private let transport: LineTransport
        private let onEvent: EventHandler
        private let onClose: CloseHandler
        private let decoder = JSONDecoder()
        private var lines = LineSplitter()
        private var closeDetail = "EOF"

        init(transport: LineTransport, onEvent: @escaping EventHandler, onClose: @escaping CloseHandler) {
            (self.transport, self.onEvent, self.onClose) = (transport, onEvent, onClose)
        }

        func consume(_ bytes: UnsafeRawBufferPointer) -> Bool {
            let (transport, decoder, onEvent) = (transport, decoder, onEvent)
            lines.append(bytes, line: { transport.route($0, decoder: decoder, onEvent: onEvent) },
                         frame: { transport.routeFrame($0, onEvent: onEvent) })
            // Part of a line is still on its way: a reply arriving is progress for the requests waiting on it.
            if !lines.pending.isEmpty { transport.progress.note() }
            guard lines.pending.count <= LineTransport.maxLineBytes else {
                closeDetail = "line exceeds \(LineTransport.maxLineBytes) bytes"
                return false
            }
            return true
        }

        func finish(detail: String?) {
            transport.readerEnded(detail: detail ?? closeDetail, onClose: onClose)
        }
    }

    var isClosed: Bool { state.withLock { $0.closed != nil } }

    /// Whether the process at the other end of the socket still exists: the kernel's peer pid
    /// (`LOCAL_PEERPID`, fixed at connect) answers `kill(pid, 0)`. False for a bridged connection, whose
    /// peer is the bridge child, not the daemon, and once the transport closed (``isClosed``: a close, a failed
    /// write, the reader's end), even while its descriptor is still open. A stopped (SIGSTOP) or
    /// busy daemon is alive: only its exit, or EOF on the socket, says it is gone.
    var peerProcessIsAlive: Bool {
        guard child == nil, !isClosed else { return false }
        let pid = socket.withLock { socket -> pid_t? in
            guard socket.fd >= 0 else { return nil }
            var pid: pid_t = 0
            var size = socklen_t(MemoryLayout<pid_t>.size)
            return getsockopt(socket.fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 && pid > 0 ? pid : nil
        }
        guard let pid else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }
    func setStreamHandler(_ handler: (@Sendable (_ streamID: String, _ line: Data) -> Void)?) { state.withLock { $0.streamHandler = handler } }

    /// Sends one command and returns the raw `ok:true` response line.
    /// `body` receives the allocated id and returns the encoded JSON object
    /// without the trailing newline. With a `timeout`, a request whose connection moves no byte for that long
    /// (none of a request written, none of a line read: ``TransportProgress``) fails with `DaemonError.timedOut`;
    /// the late reply is dropped when it comes (architecture.md 5a). A reply still arriving is never cut off.
    func request(cmd: String, timeout: Duration?, _ body: (UInt64) throws -> Data) async throws -> Response {
        // The daemon-request probe (`debug.daemon_requests`) and the slow request log: send to reply, or to the failure.
        guard latency != nil || slowLog != nil else { return try await exchange(cmd: cmd, timeout: timeout, body) }
        let sent = uptime()
        // The line as sent, kept only for the ids a slow or failed request's record names (``SlowRequestLog/idKeys``).
        var line: Data?
        do {
            let response = try await exchange(cmd: cmd, timeout: timeout) { id in
                let encoded = try body(id)
                if slowLog != nil, encoded.count <= SlowRequestLog.maxKeptLineBytes { line = encoded }
                return encoded
            }
            let waited = uptime() &- sent
            latency?.record(nanoseconds: waited, outcome: .reply)
            if waited > SlowRequestLog.slowNanoseconds {
                slowLog?.noteRequest(name: cmd, line: line, nanoseconds: waited, replyBytes: response.line.count, timeout: timeout, failure: nil)
            }
            return response
        } catch {
            let waited = uptime() &- sent
            if let latency {
                let outcome: DaemonRequestLatency.Outcome
                if case DaemonError.timedOut = error { outcome = .timedOut } else { outcome = .error }
                latency.record(nanoseconds: waited, outcome: outcome)
            }
            slowLog?.noteRequest(name: cmd, line: line, nanoseconds: waited, replyBytes: nil, timeout: timeout, failure: error)
            throw error
        }
    }

    /// The monotonic clock of the probe and of the slow request log (`CLOCK_UPTIME_RAW`, nanoseconds).
    func uptime() -> UInt64 { slowLog?.uptime() ?? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    /// ``request(cmd:timeout:_:)`` without the probe.
    private func exchange(cmd: String, timeout: Duration?, _ body: (UInt64) throws -> Data) async throws -> Response {
        let slot = ReplySlot()
        #if DEBUG || CMUX_BENCH_HOOKS
        // A traced new terminal: the request naming its id, and that request's reply.
        var traced: String?
        let submitted: Result<UInt64, any Error>
        if NewTerminalTrace.shared.isArmed {
            submitted = submit(.reply(cmd: cmd, slot), { id in
                let line = try body(id)
                traced = NewTerminalTrace.shared.requestSent(line)
                return line
            })
        } else {
            submitted = submit(.reply(cmd: cmd, slot), body)
        }
        #else
        let submitted = submit(.reply(cmd: cmd, slot), body)
        #endif
        // A failed submit resolved the slot already.
        guard case .success(let id) = submitted else { return try await slot.value() }
        let timer = DemandTimer(owner: "LineTransport.deadline")
        defer { timer.cancel() }
        if let timeout { progress.arm(timer, quiet: timeout) { [weak self] in self?.expire(id: id, after: timeout) } }
        #if DEBUG || CMUX_BENCH_HOOKS
        let response = try await slot.value()
        if let traced { NewTerminalTrace.shared.mark(.reply, terminal: traced) }
        return response
        #else
        return try await slot.value()
        #endif
    }

    /// Fails a still-pending request with `timedOut`.
    func expire(id: UInt64, after timeout: Duration) {
        let expired: (String, ReplySlot)? = state.withLock { state in state.expireReply(id) }
        guard let (cmd, slot) = expired else { return }
        slot.resolve(.failure(DaemonError.timedOut("\(cmd) (no progress for \(timeout))")))
    }

    /// Sends one command without waiting. The response is consumed and
    /// dropped; `onError` sees an `ok:false` answer. Writes reach the socket
    /// in call order.
    func sendNoReply(cmd: String, onError: (@Sendable (DaemonError) -> Void)? = nil, _ body: (UInt64) throws -> Data) throws {
        if case .failure(let error) = submit(.discard(cmd: cmd, onError: onError), body) { throw error }
    }

    /// Writes one line that has no `id` and gets no reply (`loopback-data`
    /// and the other stream lines of `loopback-forward-v1`). Ordered with
    /// every other write. False once the socket failed or closed.
    func sendLine(_ payload: Data) -> Bool {
        socket.withLock { socket in
            guard socket.fd >= 0, state.withLock({ $0.closed == nil }) else { return false }
            var line = payload
            line.append(0x0A)
            return writer.write(line) == nil
        }
    }

    /// Allocates the id, registers the waiter, and writes, all under the
    /// socket lock so `state.order` equals wire order. On failure before
    /// registration the waiter is resumed here; after it, `failAll` owns it.
    /// Returns the request id once the waiter is registered.
    @discardableResult
    func submit(_ waiter: Waiter, _ body: (UInt64) throws -> Data) -> Result<UInt64, any Error> {
        var writeFailure: String?
        var submittedID: UInt64 = 0
        let early: (any Error)? = socket.withLock { socket -> (any Error)? in
            let id: UInt64
            switch state.withLock({ state -> Result<UInt64, DaemonError> in
                if let reason = state.closed { return .failure(Self.closedError(reason)) }
                defer { state.nextID += 1 }
                return .success(state.nextID)
            }) {
            case .success(let value): id = value
            case .failure(let error): return error
            }
            let payload: Data
            do { payload = try body(id) } catch { return error }
            state.withLock { state in
                state.pending.updateValue(waiter, forKey: id)
                state.order.append(id)
                state.eventCountAtSend[id] = state.eventCount
            }
            submittedID = id
            var line = payload
            line.append(0x0A)
            if socket.fd < 0 {
                writeFailure = "socket closed"
            } else if let failure = writer.write(line) {
                // A refused connection is closed right after its one line: a write can fail
                // (broken pipe) before the reader routes that line. Keep it a busy refusal.
                let refused = state.withLock { $0.sawBusyRefusal } || Self.hasPendingBusyRefusal(fd: socket.fd)
                writeFailure = refused ? Self.busyRefusal : failure.description
            }
            return nil
        }
        if let early {
            if case .reply(_, let slot) = waiter { slot.resolve(.failure(early)) }
            return .failure(early)
        }
        if let writeFailure {
            // The socket shuts down too, so the reader reads EOF, the connection ends and its owner reconnects. Failing
            // only the pending requests left the reader in `read` on an open socket: no `onClose`, a dead transport kept
            // as ready, and a live peer the heartbeat never closes (follow-up of #28654).
            end(.lost(writeFailure))
            return .failure(DaemonError.connectionClosed(reason: writeFailure))
        }
        return .success(submittedID)
    }

    /// Closes the socket; pending requests fail with `.connectionClosed`.
    func close() {
        end(.closedByClient)
    }

    /// Ends the connection for `reason`: pending requests fail, and the socket shuts down, so the reader reads EOF
    /// and posts `onClose` (the owner reconnects unless it closed the connection itself).
    private func end(_ reason: TransportCloseReason) {
        failAll(reason)
        socket.withLock { socket in
            if socket.fd >= 0 { Darwin.shutdown(socket.fd, SHUT_RDWR) }
        }
        // A paused reader must read the EOF to end the connection.
        resumeReading()
        child?.terminate()
    }

    /// The close detail of a connection the daemon refused at its connection limit
    /// (`{"type":"refused","code":"server.busy"}`, then EOF): the daemon is alive and busy.
    static let busyRefusal = "refused: the session is at its connection limit (server.busy)"

    /// The `code` of a `cmux.protocol/2` refusal line (`type: "refused"`); a machine's link
    /// refusal (`link.refused`) adds its reason, failed check and detail.
    private struct Refusal: Decodable { var code: String?; var reason: String?; var check: String?; var detail: String? }

    /// The daemon's busy refusal line is waiting unread at the front of `fd`'s receive buffer
    /// (`MSG_PEEK`, never blocks): the connection was refused, not broken.
    static func hasPendingBusyRefusal(fd: Int32) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 512)
        let count = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, MSG_PEEK | MSG_DONTWAIT) }
        guard count > 0 else { return false }
        let head = buffer.prefix(count)
        guard let line = head.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: false).first,
              (try? JSONDecoder().decode(RefusalLine.self, from: Data(line))) == RefusalLine(type: "refused", code: "server.busy")
        else { return false }
        return true
    }

    private struct RefusalLine: Decodable, Equatable { var type: String?; var code: String? }

    // MARK: - Private

    private static func closedError(_ reason: TransportCloseReason) -> DaemonError {
        switch reason {
        case .closedByClient: .connectionClosed(reason: "closed by client")
        case .daemonShutdown: .daemonShutdown
        case .lost(let detail): .connectionClosed(reason: detail)
        }
    }

    private func failAll(_ reason: TransportCloseReason) {
        let waiters: [Waiter] = state.withLock { state in
            if state.closed == nil { state.closed = reason }
            let waiters = state.waitersInSendOrder()
            state.pending.removeAll()
            state.order.removeAll()
            state.eventCountAtSend.removeAll()
            return waiters
        }
        let error = Self.closedError(reason)
        for waiter in waiters {
            switch waiter {
            case .reply(_, let slot): slot.resolve(.failure(error))
            case .discard, .expired: break
            }
        }
    }

    /// The socket's reader stopped (EOF, a read error, an oversize line): fail what waits, close, tell the owner.
    private func readerEnded(detail closeDetail: String, onClose: CloseHandler) {
        let reason: TransportCloseReason = state.withLock { state in
            if let closed = state.closed { return closed }
            if state.sawShutdown { return .daemonShutdown }
            if state.sawBusyRefusal { return .lost(Self.busyRefusal) }
            return .lost(state.linkRefusal.map { "refused by the machine's link: \($0)" } ?? closeDetail)
        }
        failAll(reason)
        writer.close()
        socket.withLock { socket in
            if socket.fd >= 0 {
                Darwin.close(socket.fd)
                socket.fd = -1
            }
        }
        onClose(reason)
    }

    /// Event line numbers kept for reply barriers: more events than this between a command's read and its
    /// reply fall back to the count at its send.
    static let eventLineHistory = 4096

    /// Events routed so far. Read after a command's reply, it bounds every
    /// event the daemon emitted before that reply (a write barrier).
    var routedEventCount: UInt64 { state.withLock { $0.eventCount } }

    /// An `attach-frames-v1` binary frame (header and payload): an event named ``outputFrameEvent``, in
    /// wire order with the lines. The daemon counts it in `lines_written` like a line.
    private func routeFrame(_ frame: Data, onEvent: EventHandler) {
        let index = state.withLock { state -> UInt64 in
            state.lineCount += 1
            return state.noteEvent(line: state.lineCount)
        }
        onEvent(Self.outputFrameEvent, frame, index)
    }

    private func route(_ line: Data, decoder: JSONDecoder, onEvent: EventHandler) {
        let lineNumber = state.withLock { state -> UInt64 in
            state.lineCount += 1
            return state.lineCount
        }
        // The hot event (an attach `output`) names itself from one byte scan, not a JSON tree.
        if let fast = AttachLineScanner.scanOutput(line, decodeData: false), let name = fast.event, !fast.hasType {
            let index = state.withLock { state -> UInt64 in
                if name == "daemon-shutdown" { state.sawShutdown = true }
                return state.noteEvent(line: lineNumber)
            }
            onEvent(name, line, index)
            return
        }
        guard let envelope = try? decoder.decode(Envelope.self, from: line) else { return }
        // A v2 stream line goes to the stream handler of a dedicated
        // connection (`SessionJournalRead`); on the control connection it
        // travels with the raw events, in socket order (`session.events`).
        let streamed = envelope.type == "stream_item" || envelope.type == "stream_end"
        if streamed, let streamID = envelope.streamID, let handler = state.withLock({ $0.streamHandler }) {
            return handler(streamID, line)
        }
        if let name = streamed ? Self.streamEvent : envelope.event {
            let index = state.withLock { state -> UInt64 in
                if name == "daemon-shutdown" { state.sawShutdown = true }
                return state.noteEvent(line: lineNumber)
            }
            onEvent(name, line, index)
            return
        }
        if envelope.type == "refused" {
            // The one line of a connection refused at the limit, then EOF: no request ran.
            let refusal = try? decoder.decode(Refusal.self, from: line)
            if refusal?.code == "server.busy" { state.withLock { $0.sawBusyRefusal = true } }
            if let refusal, refusal.code == "link.refused" {
                // The machine refused the stream before any daemon byte; the close names why, not a bare EOF.
                let stated = [refusal.reason, refusal.check, refusal.detail].compactMap(\.self).joined(separator: ": ")
                state.withLock { $0.linkRefusal = stated.isEmpty ? "link.refused" : stated }
            }
            return
        }
        guard envelope.ok != nil || envelope.id != nil else { return }
        let waiter: (UInt64, Waiter)? = state.withLock { state in
            let id = envelope.id ?? state.order.first
            guard let id, let waiter = state.pending.removeValue(forKey: id) else { return nil }
            state.order.removeAll { $0 == id }
            let sentAt = state.eventCountAtSend.removeValue(forKey: id)
            return (state.barrier(linesWrittenBeforeRead: envelope.linesWrittenBeforeRead, sentAt: sentAt), waiter)
        }
        guard let (barrier, waiter) = waiter else { return }
        if envelope.ok == true {
            if case .reply(_, let slot) = waiter { slot.resolve(.success(Response(line: line, eventBarrier: barrier))) }
            return
        }
        let error = DaemonError.command(cmd: waiter.cmd, message: envelope.error ?? "unknown error", code: envelope.errorCode,
                                        details: envelope.errorDetails, retryable: envelope.retryable)
        switch waiter {
        case .reply(_, let slot): slot.resolve(.failure(error))
        case .discard(_, let onError): onError?(error)
        case .expired: break
        }
    }
}
