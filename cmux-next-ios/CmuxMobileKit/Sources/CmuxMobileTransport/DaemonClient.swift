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

    private let channel: any LinkChannel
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
    /// When the channel last delivered bytes: progress for ``requestReceiving`` (a large reply
    /// arrives as many chunks before its line ends).
    private var lastReceivedAt: ContinuousClock.Instant?
    private var readTask: Task<Void, Never>?
    /// Unsolicited daemon events (terminal output, tree notifications, etc.).
    /// Terminal clients pass a finite capacity so a slow renderer applies link
    /// backpressure. Other clients keep this queue effectively unbounded: their
    /// event consumer may issue replies on the same channel, so blocking the
    /// reader behind event bytes would deadlock that request.
    public nonisolated let events: DaemonEventStream
    private let eventBuffer: BoundedDaemonEventBuffer

    /// The open args of a line channel (`chief`) whose large lines may come compressed: each line of
    /// 16 KiB or more from a host that can arrives as one ``DeflatedMessage`` envelope in its place,
    /// with no newline after it (cmux-mobile-host `link_deflate.rs`). An older host ignores them and
    /// sends lines. Read that channel with a client made with `compressedLines: true`. Chief history
    /// pages are JSON that deflates about 4.5x (a 100-message page of a long Chief: 69 KB to 18 KB).
    #if canImport(Compression)
    public static let compressedLineArgs = ["compression": "deflate"]
    #else
    public static let compressedLineArgs: [String: String] = [:]  // no inflater here: the host sends lines
    #endif
    /// The longest line an envelope may inflate to (hostd's `MAX_LINE_BYTES` sends longer lines as
    /// they are): a 500-message page is under 1 MB.
    static let maxEnvelopeText = 32 << 20

    /// The `LinkError` code of a request whose deadline passed.
    public static let replyTimeout = "reply_timeout"
    public static let defaultDeadline: Duration = .seconds(15)
    /// The longest a ``requestReceiving`` request may take while its reply keeps arriving.
    public static let receiveCeiling: Duration = .seconds(180)

    public struct ReceivedLine: Sendable {
        public let data: Data
        public let sequence: UInt64
    }
    public nonisolated let orderedEvents: AsyncStream<ReceivedLine>
    private let orderedContinuation: AsyncStream<ReceivedLine>.Continuation
    private let usesOrderedEvents: Bool
    private var sequence: UInt64 = 0
    public var receivedPosition: UInt64 { sequence }

    /// Whether a line starting with 0x00 is an envelope: only on a channel opened with
    /// ``compressedLineArgs``, so no line of another channel is ever read as one.
    private let readsCompressedLines: Bool

    /// `compressedLines`: the channel was opened with ``compressedLineArgs``.
    public init(channel: any LinkChannel, orderedEvents: Bool = false, eventCapacity: Int = Int.max, compressedLines: Bool = false) {
        self.channel = channel
        readsCompressedLines = compressedLines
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
        return try await perform(id: id, line: line, deadline: deadline ?? Self.defaultDeadline, clock: clock)
    }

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
        let armedAt = ContinuousClock.now
        deadlines[id] = Task { await self.expireWithoutReceiving(id, armedAt: armedAt, stall: stall, ceiling: ceiling) }
        let write = Task { await self.send(line, ids: [id]) }
        defer { write.cancel() }
        return try await reply(id)
    }

    private func expireWithoutReceiving(_ id: String, armedAt: ContinuousClock.Instant, stall: Duration,
                                        ceiling: Duration) async {
        while true {
            let progressAt = max(armedAt, lastReceivedAt ?? armedAt)
            let due = min(progressAt + stall, armedAt + ceiling)
            do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            let now = ContinuousClock.now
            let latest = max(armedAt, lastReceivedAt ?? armedAt)
            if now - latest >= stall || now - armedAt >= ceiling { break }
        }
        fail(id: id, error: LinkError(code: Self.replyTimeout, message: "reply timed out"))
    }

    /// Closes the channel (the Mac drops its daemon connection) and fails
    /// every request still waiting.
    /// Closes the channel. `code` tells the Mac why: `eof` (the default) is a
    /// leave, and the Mac gives back the terminal sizes this channel claimed;
    /// ``reattachCloseCode`` is a channel given up to attach again at once, and
    /// the Mac keeps its hold on the grid for the next attach.
    public func close(code: String = "eof", reason: String = "") async {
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
        return try await perform(id: id, line: line, deadline: deadline ?? Self.defaultDeadline, clock: clock).data
    }

    private func perform(id: String, line: Data, deadline: Duration, clock: any Clock<Duration>) async throws -> ReceivedLine {
        try Task.checkCancellation()
        if let ended { throw ended }
        expected.insert(id)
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
        var bytes = Data()
        for item in batch {
            let id = nextRequestID()
            do { bytes.append(try line(id: id, cmd: item.cmd, params: item.params)) } catch {
                return batch.map { _ in .failure(error) }
            }
            ids.append(id)
        }
        guard !Task.isCancelled else { return ids.map { _ in .failure(CancellationError()) } }
        if let ended { return ids.map { _ in .failure(ended) } }
        expected.formUnion(ids)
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
    /// progress while the probe's write was still pending.
    public func submit(_ cmd: String, params: [String: Any] = [:],
                       deadline: Duration = DaemonClient.defaultDeadline,
                       closeChannelOnCancel: Bool = true) async throws -> String {
        start()
        let id = nextRequestID()
        let line = try line(id: id, cmd: cmd, params: params)
        try Task.checkCancellation()
        if let ended { throw ended }
        expected.insert(id)
        arm(id: id, deadline: deadline)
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
        } catch {
            for id in ids { fail(id: id, error: error) }
        }
    }

    private func discard(_ id: String) {
        deadlines.removeValue(forKey: id)?.cancel()
        expected.remove(id)
        early[id] = nil
    }

    private func fail(id: String, error: any Error) {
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
                if !chunk.isEmpty { lastReceivedAt = .now }
                buffer.append(chunk)
                // Only the new bytes are searched, and the lines that ended go in one removal. A
                // replay line of several MB (a `resized` replay holds the whole history) came in
                // 16 KiB chunks, each searched from the line's start: about 1 s for a 4 MB line and
                // 15 s for 16 MB on an M5 Max (terminal-speed micro-benchmark, 2026-12-04).
                var lineStart = 0
                var waitsForEnvelope = false
                while true {
                    // A line's first byte 0x00 (never JSON's) starts a compressed line: its header says
                    // where it ends, and its bytes may hold newlines, so it is read before any search.
                    if readsCompressedLines, lineStart < buffer.count,
                       buffer[buffer.startIndex + lineStart] == DeflatedMessage.marker {
                        // Only its header is read until the whole envelope is in: no copy per chunk.
                        let start = buffer.startIndex + lineStart
                        guard buffer.count - lineStart >= DeflatedMessage.headerBytes else { waitsForEnvelope = true; break }
                        guard let header = DeflatedMessage(header: buffer.subdata(in: start..<(start + DeflatedMessage.headerBytes))),
                              header.textBytes <= Self.maxEnvelopeText, header.deflateBytes <= Self.maxEnvelopeText else {
                            throw LinkError(code: "bad_envelope", message: "a compressed line is too large")
                        }
                        let used = DeflatedMessage.headerBytes + header.deflateBytes
                        guard buffer.count - lineStart >= used else { waitsForEnvelope = true; break }
                        guard case .whole(let text, _) = DeflatedMessage.state(buffer.subdata(in: start..<(start + used)), limit: Self.maxEnvelopeText) else {
                            throw LinkError(code: "bad_envelope", message: "a compressed line did not inflate")
                        }
                        lineStart += used
                        searched = lineStart
                        await route(text)
                        continue
                    }
                    guard let newline = nextNewline(from: max(lineStart, searched)) else { break }
                    let base = buffer.startIndex
                    let line = buffer.subdata(in: (base + lineStart)..<(base + newline))
                    lineStart = newline + 1
                    searched = lineStart
                    await route(line)
                }
                if lineStart > 0 { buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + lineStart)) }
                // An envelope still arriving is read again from its start; a line, from where the search stopped.
                searched = waitsForEnvelope ? 0 : buffer.count
            }
            await finish(LinkError(code: "closed", message: "daemon channel closed"))
        } catch {
            await finish(error)
        }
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

    private func route(_ line: Data) async {
        guard !line.isEmpty else { return }
        sequence += 1
        let received = ReceivedLine(data: line, sequence: sequence)
        guard Self.mayBeReply(line),
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let id = object["id"] as? String else {
            await yieldEvent(received)
            return
        }
        deadlines.removeValue(forKey: id)?.cancel()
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
