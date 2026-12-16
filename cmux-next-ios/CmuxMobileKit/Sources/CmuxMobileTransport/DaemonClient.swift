import CmuxSurfaceLatency
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Request/response and event client for the cmux-tui daemon protocol (v12,
/// JSON lines) carried on a link's `daemon` channel.
public actor DaemonClient {
    /// The close code of a channel given up to attach again (hostd's
    /// `size_release::REATTACH_CLOSE`): not a leave, so the Mac keeps the grid.
    public static let reattachCloseCode = "reattach"

    let channel: any LinkChannel
    /// Why the Mac closed this client's channel, once it did (``LinkChannel/closedBy``): the Mac's host refusing
    /// the channel after it opened (`unpaired`, `unavailable`) says so here.
    public nonisolated var closedBy: LinkError? { channel.closedBy }
    private var nextID = 1
    private var pending: [String: CheckedContinuation<ReceivedLine, any Error>] = [:]
    /// Ids of a batch sent but not yet awaited, and replies that came first.
    private var expected: Set<String> = []
    private var early: [String: Result<ReceivedLine, any Error>] = [:]
    private var deadlines: [String: Task<Void, Never>] = [:]
    /// Set once the channel ended; later waits fail with it.
    private var ended: (any Error)?
    private var buffer = Data()
    /// How many bytes at the start of `buffer` hold no newline: a line that arrives in many chunks
    /// is searched once, not again from its start at every chunk.
    private var searched = 0
    /// Bytes searched for a newline since the channel opened (the read loop's tests).
    private(set) var newlineSearchBytes = 0
    /// When a reply last made progress (``replyBytes`` grew): the stall timer of ``requestReceiving``
    /// (a large reply arrives as many chunks before its line ends). Events do not move it.
    private var lastReceivedAt: ContinuousClock.Instant?
    /// Bytes of replies to this client's requests the channel delivered since it opened: a reply's
    /// line once it ends, and before that the growing line a reply is still sending (its first bytes
    /// name a request this client waits for, or it is already longer than any event,
    /// ``eventSizeBound``). Events are not counted: a busy Mac sends tree deltas (a spinner's title)
    /// several times a second while a stuck `list-workspaces` reply never comes, and counting them
    /// kept that list waiting for its whole setup bound, about 31 min (review of cmux#76945). A
    /// caller watches this across many requests (a paged list of 88 pages).
    public private(set) var replyBytes: UInt64 = 0
    /// Bytes of the unterminated line at `buffer`'s start already counted in ``replyBytes``.
    private var partialCounted = 0
    /// When the line still arriving at `buffer`'s start first showed (its first chunk), for its
    /// ``ReceivedLine/firstByteAt``.
    private var partialStartedAt: ContinuousClock.Instant?
    /// An unterminated line longer than this is a reply on its way: tree deltas and the other
    /// events on a list's channel are a few KiB.
    public static let eventSizeBound = 64 * 1024
    private var readTask: Task<Void, Never>?
    /// Unsolicited daemon events (terminal output, tree notifications, etc.).
    /// Terminal clients pass a finite capacity so a slow renderer applies link
    /// backpressure. Other clients keep this queue effectively unbounded: their
    /// event consumer may issue replies on the same channel, so blocking the
    /// reader behind event bytes would deadlock that request.
    public nonisolated let events: DaemonEventStream
    private let eventBuffer: BoundedDaemonEventBuffer
    /// Requests waiting for a reply, timed for the `rpc` latency surface (OBSERVABILITY.md). Every
    /// request is registered at the one place it starts (`expected.insert`) and ended where its
    /// reply, failure or deadline lands (`route`, `fail`), so no call site is instrumented.
    private var rpcLedger = RPCLedger<String>()
    /// Requests waiting, for the session timeline (empty while it is off): ``DaemonClient+Timeline``.
    var timelineRequests: [String: TimelineRequest] = [:]
    private let latency: SurfaceLatencyReporter

    /// Asked when a ``requestReceiving`` reply brought no bytes for its stall window: whether the
    /// link itself still answers (``setLiveness(_:)``). Nil: a stall fails the request, as before.
    private var stillAlive: (@Sendable () async -> Bool)?
    /// How many times a stalled ``requestReceiving`` waited on because its link still answered.
    public private(set) var stallsOutlived = 0

    /// The `LinkError` code of a request whose deadline passed.
    public static let replyTimeout = "reply_timeout"
    public static let defaultDeadline: Duration = .seconds(15)
    /// How long a ``requestReceiving`` reply may bring nothing on a link that still answers
    /// (``setLiveness(_:)``): four stall windows, a minute at the default. A path change, or a
    /// relay's queue ahead of the reply, is over well within it.
    public static func liveStallLimit(_ stall: Duration) -> Duration { stall * 4 }
    /// The longest a ``requestReceiving`` request may take while its reply keeps arriving.
    public static let receiveCeiling: Duration = .seconds(180)

    public struct ReceivedLine: Sendable {
        public let data: Data
        public let sequence: UInt64
        /// When the line's first bytes reached this client (nil when they came with its end in
        /// one read), for the list's load timing (`WorkspaceListLoad`).
        public var firstByteAt: ContinuousClock.Instant? = nil
        /// When the line ended.
        public var receivedAt: ContinuousClock.Instant = .now
        /// Bytes the line took on the channel: its compressed size when it came deflated, else its
        /// length and newline.
        public var wireBytes: Int = 0

        public init(data: Data, sequence: UInt64, firstByteAt: ContinuousClock.Instant? = nil,
                    receivedAt: ContinuousClock.Instant = .now, wireBytes: Int? = nil) {
            self.data = data
            self.sequence = sequence
            self.firstByteAt = firstByteAt
            self.receivedAt = receivedAt
            self.wireBytes = wireBytes ?? data.count + 1
        }
    }
    public nonisolated let orderedEvents: AsyncStream<ReceivedLine>
    private let orderedContinuation: AsyncStream<ReceivedLine>.Continuation
    private let usesOrderedEvents: Bool
    private var sequence: UInt64 = 0
    public var receivedPosition: UInt64 { sequence }

    /// Whether `channel` was opened with `DeflatedMessage.channelArgs`. Only then is a line that starts
    /// with 0x00 a compressed envelope; every other channel (terminal attach, input, host size, ...)
    /// routes it as a text line, as before compression existed: a terminal stream can carry a
    /// non-JSON line that starts with a NUL byte, and reading it as an envelope would end the channel.
    private let compressed: Bool

    public init(channel: any LinkChannel, orderedEvents: Bool = false, eventCapacity: Int = Int.max,
                compressed: Bool = false, latency: SurfaceLatencyReporter = .shared) {
        self.channel = channel
        self.compressed = compressed
        self.latency = latency
        let eventBuffer = BoundedDaemonEventBuffer(capacity: eventCapacity, initiallyClosed: orderedEvents)
        self.eventBuffer = eventBuffer
        self.events = DaemonEventStream(buffer: eventBuffer)
        (self.orderedEvents, orderedContinuation) = AsyncStream.makeStream()
        usesOrderedEvents = orderedEvents
        if !orderedEvents { orderedContinuation.finish() }
    }

    public func start() {
        guard readTask == nil else { return }
        readTask = Task { await self.readLoop() }
    }

    private func line(id: String, cmd: String, params: [String: Any]) throws -> Data {
        var object = params
        object["id"] = id
        object["cmd"] = cmd
        var line = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        line.append(0x0A)
        return line
    }

    private func nextRequestID() -> String {
        defer { nextID += 1 }
        return "m\(nextID)"
    }

    /// Sends `{"id", "cmd", ...params}` and returns the raw JSON reply line.
    /// The default deadline is 15 seconds. A reply that has not come by then fails with
    /// `LinkError` `reply_timeout` (a late reply is dropped).
    public func request(_ cmd: String, params: [String: Any] = [:], deadline: Duration? = nil,
                        clock: any Clock<Duration> = ContinuousClock()) async throws -> Data {
        try await requestOrdered(cmd, params: params, deadline: deadline, clock: clock).data
    }

    public func requestOrdered(_ cmd: String, params: [String: Any] = [:], deadline: Duration? = nil,
                               clock: any Clock<Duration> = ContinuousClock()) async throws -> ReceivedLine {
        start()
        let id = nextRequestID()
        let line = try line(id: id, cmd: cmd, params: params)
        return try await perform(id: id, op: Self.op(cmd), cmd: cmd, line: line, deadline: deadline ?? Self.defaultDeadline, clock: clock)
    }

    private static func op(_ method: String) -> String? { RPCCatalog.op(channel: .daemon, method: method) }

    /// `requestOrdered` for a reply that may be large (a whole workspace tree, the personal
    /// order): its deadline counts from the last bytes the channel received, not from the
    /// start, up to `ceiling` in all. A big reply still arriving over a slow link (a TURN
    /// relay on cellular) is not cut at `stall` and asked for again: on 2026-12-02 a 1.3 MB
    /// `list-workspaces` took longer than 15 s every time, each retry queued another 1.3 MB
    /// behind it, and the list never went live (New Workspace stayed gray).
    public func requestReceiving(_ cmd: String, params: [String: Any] = [:],
                                 stall: Duration = DaemonClient.defaultDeadline,
                                 ceiling: Duration = DaemonClient.receiveCeiling) async throws -> ReceivedLine {
        start()
        let id = nextRequestID()
        let line = try line(id: id, cmd: cmd, params: params)
        try Task.checkCancellation()
        if let ended { throw ended }
        expected.insert(id)
        rpcLedger.begin(id, op: Self.op(cmd), reporter: latency)
        timelineBegin(id, op: Self.op(cmd), cmd: cmd)
        armReceiving(id: id, stall: stall, ceiling: ceiling)
        let write = Task { await self.send(line, ids: [id]) }
        defer { write.cancel() }
        return try await reply(id)
    }

    private func armReceiving(id: String, stall: Duration, ceiling: Duration) {
        let armedAt = ContinuousClock.now
        deadlines[id] = Task { await self.expireWithoutReceiving(id, armedAt: armedAt, stall: stall, ceiling: ceiling) }
    }

    private func expireWithoutReceiving(_ id: String, armedAt: ContinuousClock.Instant, stall: Duration,
                                        ceiling: Duration) async {
        // When the link last answered for this request while its reply brought nothing.
        var answeredAt = armedAt
        while true {
            let progressAt = max(answeredAt, lastReceivedAt ?? armedAt)
            let due = min(progressAt + stall, armedAt + ceiling)
            do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            let now = ContinuousClock.now
            if now - armedAt >= ceiling { break }
            let latest = max(answeredAt, lastReceivedAt ?? armedAt)
            guard now - latest >= stall else { continue }
            // No bytes of the reply for the window. On a link that still answers, the reply is
            // waiting behind what the link carries first (a chat's stream on a narrow relay), or the
            // link is changing paths: giving the request up closes its channel and asks again behind
            // the same queue (the Workspaces list over cellular never arrived, 2026-12-09). Only a
            // link that is silent too fails it here.
            // That holds for `liveStallLimit` without a byte: past it the reply is not coming on
            // this channel (a daemon that never answers), and the caller's next bind is the remedy.
            guard now - max(armedAt, lastReceivedAt ?? armedAt) < Self.liveStallLimit(stall),
                  let stillAlive, await stillAlive() else { break }
            guard !Task.isCancelled else { return }
            stallsOutlived += 1
            answeredAt = .now
        }
        fail(id: id, error: LinkError(code: Self.replyTimeout, message: "reply timed out"))
    }

    /// `check` says whether this channel's link still answers (a probe of the link, not of this
    /// channel). With it, a ``requestReceiving`` whose reply brings nothing for its stall window
    /// is failed only when the link is silent too, or after ``liveStallLimit(_:)`` without a byte,
    /// and at its ceiling whatever the link says.
    public func setLiveness(_ check: (@Sendable () async -> Bool)?) {
        stillAlive = check
    }

    /// Closes the channel (the Mac drops its daemon connection) and fails
    /// every request still waiting. `code` tells the Mac why: `eof` (the default) is a
    /// leave, and the Mac gives back the terminal sizes this channel claimed;
    /// ``reattachCloseCode`` is a channel given up to attach again at once, and
    /// the Mac keeps its hold on the grid for the next attach.
    public func close(code: String = "eof", reason: String = "") async {
        // Closed here: requests still waiting are abandoned, not failures of the link.
        rpcLedger = RPCLedger()
        readTask?.cancel()
        await channel.close(code: code, reason: reason)
        await finish(LinkError(code: "closed", message: "daemon channel closed"))
    }

    /// Sends a `cmux.protocol/2` request (`machine` and `session` default to
    /// `current`, as the Mac app's `ResourceRequestEnvelope`) and returns the
    /// raw response line (`ok`, `result` or `error`).
    ///
    /// The default deadline is 15 seconds. A reply that has not come by then fails with
    /// `LinkError` `reply_timeout` (a late reply is dropped), so
    /// a request on a link that went quiet never waits forever.
    public func resourceRequest(_ operation: String, params: sending [String: Any] = [:], idempotencyKey: String? = nil,
                                deadline: Duration? = nil, clock: any Clock<Duration> = ContinuousClock()) async throws -> Data {
        start()
        let id = "r\(nextID)"
        nextID += 1
        var fields = params
        fields["machine"] = fields["machine"] ?? "current"
        fields["session"] = fields["session"] ?? "current"
        var object: [String: Any] = ["protocol": "cmux.protocol/2", "type": "request", "id": id, "operation": operation, "params": fields]
        if let idempotencyKey { object["idempotency_key"] = idempotencyKey }
        var line = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        line.append(0x0A)
        return try await perform(id: id, op: Self.op(operation), cmd: operation, line: line, deadline: deadline ?? Self.defaultDeadline, clock: clock).data
    }

    private func perform(id: String, op: String?, cmd: String, line: Data, deadline: Duration, clock: any Clock<Duration>) async throws -> ReceivedLine {
        try Task.checkCancellation()
        if let ended { throw ended }
        expected.insert(id)
        rpcLedger.begin(id, op: op, reporter: latency)
        timelineBegin(id, op: op, cmd: cmd)
        arm(id: id, deadline: deadline, clock: clock)
        let write = Task { await self.send(line, ids: [id]) }
        defer { write.cancel() }
        return try await reply(id)
    }

    private func arm(id: String, deadline: Duration, clock: any Clock<Duration> = ContinuousClock()) {
        deadlines[id] = Task { await self.expire(id, after: deadline, clock: clock) }
    }

    private func expire(_ id: String, after deadline: Duration, clock: any Clock<Duration>) async {
        do { try await clock.sleep(for: deadline) } catch { return }
        guard !Task.isCancelled else { return }
        fail(id: id, error: LinkError(code: Self.replyTimeout, message: "reply timed out"))
    }

    /// Sends every request in one write, in order, and returns their replies
    /// in the same order: one round trip instead of one per request (the
    /// daemon handles a connection's lines in order). A failed request is a
    /// `.failure` in its slot; a failed write fails them all.
    public func requests(_ batch: [(cmd: String, params: [String: Any])],
                         deadline: Duration = DaemonClient.defaultDeadline) async -> [Result<Data, any Error>] {
        await requestsOrdered(batch, deadline: deadline).map { $0.map(\.data) }
    }

    public func requestsOrdered(_ batch: [(cmd: String, params: [String: Any])],
                                deadline: Duration = DaemonClient.defaultDeadline) async -> [Result<ReceivedLine, any Error>] {
        start()
        var ids: [String] = []
        var ops: [(op: String?, cmd: String)] = []
        var bytes = Data()
        for item in batch {
            let id = nextRequestID()
            do { bytes.append(try line(id: id, cmd: item.cmd, params: item.params)) } catch {
                return batch.map { _ in .failure(error) }
            }
            ids.append(id)
            ops.append((Self.op(item.cmd), item.cmd))
        }
        guard !Task.isCancelled else { return ids.map { _ in .failure(CancellationError()) } }
        if let ended { return ids.map { _ in .failure(ended) } }
        expected.formUnion(ids)
        for (id, op) in zip(ids, ops) {
            rpcLedger.begin(id, op: op.op, reporter: latency)
            timelineBegin(id, op: op.op, cmd: op.cmd)
        }
        for id in ids { arm(id: id, deadline: deadline) }
        let write = Task { await self.send(bytes, ids: ids) }
        defer { write.cancel() }
        var results: [Result<ReceivedLine, any Error>] = []
        for id in ids {
            do { results.append(.success(try await reply(id))) } catch { results.append(.failure(error)) }
        }
        return results
    }

    /// Writes one request and returns its id once the write is done, without
    /// waiting for the reply (``reply(to:)``). A caller that awaits each
    /// submit before the next keeps its requests in order on the channel
    /// while several are unanswered (the daemon handles a connection's lines
    /// in order). `closeChannelOnCancel` is false only for best-effort probes:
    /// cancelling a probe must not tear down a channel that made ordinary
    /// progress while the probe's write was still pending. `receiving`: the reply's deadline
    /// counts from the last bytes the channel received (``requestReceiving``), for a reply that
    /// may be large or wait behind one; `deadline` still bounds the write.
    public func submit(_ cmd: String, params: [String: Any] = [:],
                       deadline: Duration = DaemonClient.defaultDeadline,
                       closeChannelOnCancel: Bool = true, receiving: Bool = false) async throws -> String {
        start()
        let id = nextRequestID()
        let line = try line(id: id, cmd: cmd, params: params)
        try Task.checkCancellation()
        if let ended { throw ended }
        expected.insert(id)
        rpcLedger.begin(id, op: Self.op(cmd), reporter: latency)
        timelineBegin(id, op: Self.op(cmd), cmd: cmd)
        if receiving {
            armReceiving(id: id, stall: deadline, ceiling: Self.receiveCeiling)
        } else {
            arm(id: id, deadline: deadline)
        }
        do {
            let channel = self.channel
            try await LinkDeadline.run(timeout: deadline,
                                       timeoutError: LinkError(code: "write_timeout", message: "write timed out"),
                                       operation: { try await channel.send(line) },
                                       onCancel: {
                                           if closeChannelOnCancel {
                                               await channel.close(code: "timeout", reason: "write interrupted")
                                           }
                                       })
        } catch {
            discard(id)
            throw error
        }
        return id
    }

    /// The reply to a ``submit(_:params:)``ed request, which may already have come.
    public func reply(to id: String) async throws -> Data {
        try await reply(id).data
    }

    /// The reply to batch request `id`, which may already have come.
    private func reply(_ id: String) async throws -> ReceivedLine {
        try await withTaskCancellationHandler {
            try await self.waitForReply(id)
        } onCancel: {
            self.cancelReply(id)
        }
    }

    private nonisolated func cancelReply(_ id: String) {
        Task { await self.fail(id: id, error: CancellationError()) }
    }

    private func waitForReply(_ id: String) async throws -> ReceivedLine {
        if Task.isCancelled {
            discard(id)
            throw CancellationError()
        }
        if let result = early.removeValue(forKey: id) { return try result.get() }
        if let ended {
            discard(id)
            throw ended
        }
        guard expected.contains(id) else {
            throw LinkError(code: "unknown_request", message: "Request is no longer waiting")
        }
        return try await withCheckedThrowingContinuation { continuation in
            registerReply(id, continuation)
        }
    }

    private func registerReply(_ id: String, _ continuation: CheckedContinuation<ReceivedLine, any Error>) {
        expected.remove(id)
        pending[id] = continuation
    }

    private func send(_ data: Data, ids: [String]) async {
        do {
            try Task.checkCancellation()
            try await channel.send(data)
            timelineSent(ids, bytes: data.count)
        } catch {
            for id in ids { fail(id: id, error: error) }
        }
    }

    private func discard(_ id: String) {
        rpcLedger.drop(id)
        timelineRequests[id] = nil
        deadlines.removeValue(forKey: id)?.cancel()
        expected.remove(id)
        early[id] = nil
    }

    private func fail(id: String, error: any Error) {
        timelineEnd(id, error: error)
        if let outcome = LatencyOutcome.of(error) {
            rpcLedger.end(id, outcome: outcome, reporter: latency)
        } else {
            rpcLedger.drop(id)
        }
        deadlines.removeValue(forKey: id)?.cancel()
        if let waiter = pending.removeValue(forKey: id) {
            waiter.resume(throwing: error)
        } else if expected.remove(id) != nil {
            early[id] = .failure(error)
        }
    }

    private func readLoop() async {
        do {
            while let chunk = try await channel.receive() {
                #if DEBUG
                ReceivedByteCount.shared.add(chunk.count)
                if TerminalLatencyTrace.isEnabled, TerminalLatencyTrace.shared.isWatched(ObjectIdentifier(self)),
                   chunk.range(of: Data(#""output""#.utf8)) != nil {
                    TerminalLatencyTrace.hit(.rx, bytes: chunk.count)
                }
                #endif
                buffer.append(chunk)
                if try await drain() { continue }
                notePartialReply()
            }
            await finish(LinkError(code: "closed", message: "daemon channel closed"))
        } catch {
            await finish(error)
        }
    }

    /// Routes every whole line at `buffer`'s start: text lines end at a newline, and a compressed
    /// line (`DeflatedMessage`, on a channel opened with its args) at the end its header gives; its
    /// bytes may hold newlines, so no newline is looked for past a line that ends right before one.
    /// Returns whether `buffer` now starts with an envelope still arriving (its progress is counted).
    private func drain() async throws -> Bool {
        while true {
            #if canImport(Compression)
            if compressed, try await readEnvelopes() { return true }
            var envelopeNext = false
            #endif
            // Only the new bytes are searched, and the lines that ended go in one removal. A
            // replay line of several MB (a `resized` replay holds the whole history) came in
            // 16 KiB chunks, each searched from the line's start: about 1 s for a 4 MB line and
            // 15 s for 16 MB on an M5 Max (terminal-speed micro-benchmark, 2026-12-04).
            var lineStart = 0
            while let newline = nextNewline(from: max(lineStart, searched)) {
                let base = buffer.startIndex
                let line = buffer.subdata(in: (base + lineStart)..<(base + newline))
                let counted = lineStart == 0 ? partialCounted : 0
                if lineStart == 0 { partialCounted = 0 }
                lineStart = newline + 1
                searched = lineStart
                await route(line, counted: counted)
                #if canImport(Compression)
                if compressed, lineStart < buffer.count, buffer[base + lineStart] == DeflatedMessage.marker {
                    envelopeNext = true
                    break
                }
                #endif
            }
            if lineStart > 0 { buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + lineStart)) }
            #if canImport(Compression)
            if envelopeNext {
                searched = 0
                continue
            }
            #endif
            searched = buffer.count
            return false
        }
    }

    #if canImport(Compression)
    /// The longest line text an envelope may say it holds (a whole tree of a large Mac is a few MB).
    public static let envelopeTextLimit = 64 << 20

    /// Reads the envelopes at `buffer`'s start (a line boundary): each whole one is routed as its
    /// line; one still arriving counts as reply progress, as a long text line does. Returns whether
    /// `buffer` starts with an envelope still arriving (the read waits for more bytes), false once
    /// it starts with text (or is empty). A bad envelope ends the channel: the bytes after it
    /// cannot be framed.
    private func readEnvelopes() async throws -> Bool {
        while buffer.first == DeflatedMessage.marker {
            switch DeflatedMessage.state(buffer, limit: Self.envelopeTextLimit) {
            case .waiting:
                noteEnvelopeProgress()
                return true
            case let .whole(text, used):
                let counted = partialCounted
                partialCounted = 0
                envelopeIsReply = nil
                buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + used))
                searched = 0
                await route(text, counted: counted, wire: used)
            case .bad:
                throw LinkError(code: "protocol", message: "a compressed daemon line could not be read")
            }
        }
        return false
    }

    /// Whether the envelope at `buffer`'s start is a reply to this client: read once from its first
    /// inflated bytes (or its size: past any event's), then kept until it ends.
    private var envelopeIsReply: Bool?

    /// The envelope at `buffer`'s start grew: its compressed bytes count as reply progress when it is
    /// a reply to this client, as the text of a long line does (``notePartialReply``).
    private func noteEnvelopeProgress() {
        let count = buffer.count
        guard count > partialCounted else { return }
        if envelopeIsReply == nil {
            if let header = DeflatedMessage(header: buffer), header.textBytes > Self.eventSizeBound {
                envelopeIsReply = true
            } else if let head = DeflatedMessage.textPrefix(buffer, count: 48) {
                envelopeIsReply = Self.replyID(head).map(waitsFor) ?? false
            }
        }
        guard envelopeIsReply == true else { return }
        if partialCounted == 0 { partialStartedAt = partialStartedAt ?? .now }
        noteReplyProgress(count - partialCounted)
        partialCounted = count
    }
    #endif

    /// The id in `head` when it starts `{"id":"ID"`, the daemon's replies' first key.
    static func replyID(_ head: Data) -> String? {
        let opener = Data(#"{"id":""#.utf8)
        guard head.starts(with: opener) else { return nil }
        let rest = head.dropFirst(opener.count)
        guard let quote = rest.firstIndex(of: 0x22) else { return nil }
        return String(data: Data(rest[rest.startIndex..<quote]), encoding: .utf8)
    }

    /// The offset (from `buffer`'s start) of its first newline at or after `offset`.
    private func nextNewline(from offset: Int) -> Int? {
        guard offset < buffer.count else { return nil }
        newlineSearchBytes += buffer.count - offset
        return buffer.withUnsafeBytes { raw -> Int? in
            guard let base = raw.baseAddress, let hit = memchr(base + offset, 0x0A, raw.count - offset) else { return nil }
            return base.distance(to: UnsafeRawPointer(hit))
        }
    }

    /// Whether `line` may be a reply: it holds the bytes `"id"`, or a string escape (with which a key
    /// could spell `id` otherwise). A line with neither has no `id` key and is an event, routed
    /// without a JSON parse: terminal output is base64 (neither quotes nor backslashes in it), and its
    /// lines were parsed here only to find no `id`, then again by the event's reader.
    static func mayBeReply(_ line: Data) -> Bool {
        line.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            let count = raw.count
            if memchr(base, 0x5C, count) != nil { return true }
            var at = 0
            while at < count, let hit = memchr(base + at, 0x22, count - at) {
                let quote = base.distance(to: UnsafeRawPointer(hit))
                if quote + 3 < count, raw[quote + 1] == 0x69, raw[quote + 2] == 0x64, raw[quote + 3] == 0x22 { return true }
                at = quote + 1
            }
            return false
        }
    }

    /// The unterminated line at `buffer`'s start grew: counted as reply progress when it is a reply
    /// to this client (its first bytes say so) or past any event's size.
    private func notePartialReply() {
        let count = buffer.count
        guard count > partialCounted else { return }
        guard count > Self.eventSizeBound || startsReplyWaitedFor() else { return }
        if partialCounted == 0 { partialStartedAt = partialStartedAt ?? .now }
        noteReplyProgress(count - partialCounted)
        partialCounted = count
    }

    /// Whether `buffer` starts `{"id":"ID"` for a request this client still waits for (the daemon's
    /// replies put the id first; a reply that does not is counted once its line ends, or once it is
    /// past ``eventSizeBound``).
    private func startsReplyWaitedFor() -> Bool {
        Self.replyID(buffer.prefix(48)).map(waitsFor) ?? false
    }

    /// A request this client sent and has no answer to yet.
    private func waitsFor(_ id: String) -> Bool { expected.contains(id) || pending[id] != nil }

    private func noteReplyProgress(_ bytes: Int) {
        guard bytes > 0 else { return }
        replyBytes &+= UInt64(bytes)
        lastReceivedAt = .now
        timelineFirstByte()
    }

    /// `counted`: bytes of this line already counted as reply progress while it arrived. `wire`: the
    /// bytes it took on the channel when that is not its length and newline (a compressed line).
    private func route(_ line: Data, counted: Int = 0, wire: Int? = nil) async {
        guard !line.isEmpty else { return }
        sequence += 1
        // A line that was counted while it arrived started then; the next line starts afresh.
        let firstByteAt = counted > 0 ? partialStartedAt : nil
        if counted > 0 { partialStartedAt = nil }
        let received = ReceivedLine(data: line, sequence: sequence, firstByteAt: firstByteAt, wireBytes: wire ?? line.count + 1)
        guard Self.mayBeReply(line),
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let id = object["id"] as? String else {
            await yieldEvent(received)
            return
        }
        if waitsFor(id) { noteReplyProgress((wire ?? line.count + 1) - counted) }
        deadlines.removeValue(forKey: id)?.cancel()
        // An error answer is a failed request; its round trip is still the Mac's.
        rpcLedger.end(id, outcome: object["error"] != nil || (object["ok"] as? Bool) == false ? .fail : .ok, reporter: latency)
        timelineEnd(id, ok: !(object["error"] != nil || (object["ok"] as? Bool) == false), bytes: wire ?? line.count + 1)
        if let continuation = pending.removeValue(forKey: id) {
            continuation.resume(returning: received)
        } else if expected.remove(id) != nil {
            early[id] = .success(received)
        } else if !(id.hasPrefix("m") || id.hasPrefix("r")) || Int(id.dropFirst()) == nil {
            await yieldEvent(received)
        }
    }

    private func yieldEvent(_ received: ReceivedLine) async {
        if usesOrderedEvents { orderedContinuation.yield(received) }
        else { _ = await eventBuffer.push(received.data) }
    }

    private func finish(_ error: any Error) async {
        // The channel ended under requests still waiting (a link that dropped): each is a failure.
        rpcLedger.endAll(outcome: LatencyOutcome.of(error) ?? .fail, reporter: latency)
        timelineEndAll(error)
        ended = error
        for (_, continuation) in pending { continuation.resume(throwing: error) }
        pending.removeAll()
        for task in deadlines.values { task.cancel() }
        deadlines.removeAll()
        expected.removeAll()
        orderedContinuation.finish()
        await eventBuffer.finish()
    }
}
