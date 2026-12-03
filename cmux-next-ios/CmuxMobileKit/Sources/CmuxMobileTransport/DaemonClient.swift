import Foundation

/// Request/response and event client for the cmux-tui daemon protocol (v12,
/// JSON lines) carried on a link's `daemon` channel.
public actor DaemonClient {
    private let channel: any LinkChannel
    private var nextID = 1
    private var pending: [String: CheckedContinuation<ReceivedLine, any Error>] = [:]
    /// Ids of a batch sent but not yet awaited, and replies that came first.
    private var expected: Set<String> = []
    private var early: [String: Result<ReceivedLine, any Error>] = [:]
    private var deadlines: [String: Task<Void, Never>] = [:]
    /// ``submit``ted requests, whose deadline counts from their last progress, not from the start.
    private var watches: [String: Watch] = [:]
    private var writers: [String: Task<Void, any Error>] = [:]
    private var stalledWrites: Set<String> = []
    /// Set once the channel ended; later waits fail with it.
    private var ended: (any Error)?
    private var buffer = Data()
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

    /// The `LinkError` code of a request whose deadline passed.
    public static let replyTimeout = "reply_timeout"
    public static let defaultDeadline: Duration = .seconds(15)
    /// The longest a ``submit``ted request may keep going while it makes progress. The daemon
    /// remembers a send's key for 600 s (`DAEMON_KEY_TTL`); half of that keeps a keyed resend
    /// from ever applying twice.
    public static let progressCeiling: Duration = .seconds(300)
    /// The longest a ``requestReceiving`` request may take while its reply keeps arriving.
    public static let receiveCeiling: Duration = .seconds(180)
    /// ``submit``ted requests answered later than their deadline after they were armed: each one
    /// a fixed wall clock would have cut while it was still moving.
    public private(set) var outlivedFixedDeadline = 0

    /// A ``submit``ted request's progress. While its write is in progress, bytes the link takes
    /// (``LinkChannel/sentBytes``) are progress; then its write completing, and a reply to an
    /// earlier request (the daemon answers a connection's lines in order). Events are not: they
    /// do not prove the uplink, and a reply to a later request means ours was lost.
    private struct Watch {
        let armedAt: ContinuousClock.Instant
        var progressAt: ContinuousClock.Instant
        let stall: Duration
        let number: Int?
        var writing = true
        var sent: UInt64?
    }

    public struct ReceivedLine: Sendable {
        public let data: Data
        public let sequence: UInt64
    }
    public nonisolated let orderedEvents: AsyncStream<ReceivedLine>
    private let orderedContinuation: AsyncStream<ReceivedLine>.Continuation
    private let usesOrderedEvents: Bool
    private var sequence: UInt64 = 0
    public var receivedPosition: UInt64 { sequence }

    public init(channel: any LinkChannel, orderedEvents: Bool = false, eventCapacity: Int = Int.max) {
        self.channel = channel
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

    /// `request` with the params as a JSON object's bytes, decoded inside the actor, so a
    /// caller on another actor sends only `Data` (a `[String: Any]` is not Sendable).
    public func request(_ cmd: String, json params: Data, deadline: Duration? = nil,
                        clock: any Clock<Duration> = ContinuousClock()) async throws -> Data {
        let fields = (try JSONSerialization.jsonObject(with: params)) as? [String: Any] ?? [:]
        return try await request(cmd, params: fields, deadline: deadline, clock: clock)
    }

    public func requestOrdered(_ cmd: String, params: [String: Any] = [:], deadline: Duration? = nil,
                               clock: any Clock<Duration> = ContinuousClock()) async throws -> ReceivedLine {
        start()
        let id = nextRequestID()
        let line = try line(id: id, cmd: cmd, params: params)
        // A span per round trip of the user action this runs for (PhoneTrace; off: one check).
        let traced = PhoneTrace.trips != nil
        let started = traced ? PhoneTrace.Recorder.now() : 0
        defer { if traced { PhoneTrace.roundTrip(cmd, start: started) } }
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
        let traced = PhoneTrace.trips != nil
        let started = traced ? PhoneTrace.Recorder.now() : 0
        defer { if traced { PhoneTrace.roundTrip(cmd, start: started) } }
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
    public func close() async {
        readTask?.cancel()
        await channel.close(code: "eof", reason: "")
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
        let line = try resourceLine(id: id, operation: operation, params: params, idempotencyKey: idempotencyKey)
        let traced = PhoneTrace.trips != nil
        let started = traced ? PhoneTrace.Recorder.now() : 0
        defer { if traced { PhoneTrace.roundTrip(operation, start: started) } }
        return try await perform(id: id, line: line, deadline: deadline ?? Self.defaultDeadline, clock: clock).data
    }

    private func resourceLine(id: String, operation: String, params: [String: Any], idempotencyKey: String? = nil) throws -> Data {
        var fields = params
        fields["machine"] = fields["machine"] ?? "current"
        fields["session"] = fields["session"] ?? "current"
        var object: [String: Any] = ["protocol": "cmux.protocol/2", "type": "request", "id": id, "operation": operation, "params": fields]
        if let idempotencyKey { object["idempotency_key"] = idempotencyKey }
        var line = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        line.append(0x0A)
        return line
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

    /// `resources` are `cmux.protocol/2` operations (``resourceRequest``) written after `batch`
    /// in the same write; their replies follow `batch`'s in the result, in order.
    public func requestsOrdered(_ batch: [(cmd: String, params: [String: Any])],
                                resources: [(operation: String, params: [String: Any])] = [],
                                deadline: Duration = DaemonClient.defaultDeadline) async -> [Result<ReceivedLine, any Error>] {
        let traced = PhoneTrace.trips != nil
        let started = traced ? PhoneTrace.Recorder.now() : 0
        defer {
            if traced { PhoneTrace.roundTrip(batch.first?.cmd ?? resources.first?.operation ?? "batch", start: started,
                                             args: ["requests": batch.count + resources.count]) }
        }
        let split = await requestsOrdered(batch, resources: resources, deadline: deadline, head: batch.count + resources.count)
        return split.head + (await split.rest.value)
    }

    /// ``requestsOrdered(_:resources:deadline:)`` whose first `head` replies return as soon as
    /// they come, and the rest through `rest`: one write, one round trip, but a caller that
    /// needs only the first replies does not wait behind a large later one (the setup's
    /// `list-personal`, 1.9 MB on a busy Mac, behind a 53 KB first window). Cancelling `rest`
    /// fails its requests.
    public func requestsOrdered(_ batch: [(cmd: String, params: [String: Any])],
                                resources: [(operation: String, params: [String: Any])] = [],
                                deadline: Duration = DaemonClient.defaultDeadline,
                                head: Int) async -> (head: [Result<ReceivedLine, any Error>],
                                                     rest: Task<[Result<ReceivedLine, any Error>], Never>) {
        switch sendBatch(batch, resources: resources, deadline: deadline) {
        case .failure(let notSent):
            let failed = notSent.results
            let headCount = min(max(0, head), failed.count)
            let rest = Array(failed.dropFirst(headCount))
            return (Array(failed.prefix(headCount)), Task { rest })
        case .success(let written):
            let ids = written.ids
            let write = written.write
            let headIDs = ids.prefix(max(0, head))
            let restIDs = Array(ids.dropFirst(max(0, head)))
            var results: [Result<ReceivedLine, any Error>] = []
            for id in headIDs {
                do { results.append(.success(try await reply(id))) } catch { results.append(.failure(error)) }
            }
            if restIDs.isEmpty {
                write.cancel()
                return (results, Task { [] })
            }
            let rest = Task { [self] () -> [Result<ReceivedLine, any Error>] in
                defer { write.cancel() }
                var tail: [Result<ReceivedLine, any Error>] = []
                for id in restIDs {
                    do { tail.append(.success(try await self.reply(id))) } catch { tail.append(.failure(error)) }
                }
                return tail
            }
            return (results, rest)
        }
    }

    /// Writes a batch in one write and arms each request's deadline; the write's task and
    /// the ids, or (`failure`) the result of every request when nothing was written.
    private func sendBatch(_ batch: [(cmd: String, params: [String: Any])],
                           resources: [(operation: String, params: [String: Any])],
                           deadline: Duration) -> Result<(ids: [String], write: Task<Void, Never>), BatchNotSent> {
        start()
        var ids: [String] = []
        var bytes = Data()
        let count = batch.count + resources.count
        for item in batch {
            let id = nextRequestID()
            do { bytes.append(try line(id: id, cmd: item.cmd, params: item.params)) } catch {
                return .failure(BatchNotSent(results: (0..<count).map { _ in .failure(error) }))
            }
            ids.append(id)
        }
        for item in resources {
            let id = "r\(nextID)"
            nextID += 1
            do { bytes.append(try resourceLine(id: id, operation: item.operation, params: item.params)) } catch {
                return .failure(BatchNotSent(results: (0..<count).map { _ in .failure(error) }))
            }
            ids.append(id)
        }
        guard !Task.isCancelled else { return .failure(BatchNotSent(results: ids.map { _ in .failure(CancellationError()) })) }
        if let ended { return .failure(BatchNotSent(results: ids.map { _ in .failure(ended) })) }
        expected.formUnion(ids)
        for id in ids { arm(id: id, deadline: deadline) }
        let write = Task { await self.send(bytes, ids: ids) }
        return .success((ids, write))
    }

    /// A batch that was never written: the result of each of its requests.
    struct BatchNotSent: Error {
        let results: [Result<ReceivedLine, any Error>]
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
        watch(id: id, stall: deadline)
        let writeTimeout = LinkError(code: "write_timeout", message: "write timed out")
        let channel = self.channel
        let writer = Task {
            try await LinkDeadline.run(timeout: Self.progressCeiling, timeoutError: writeTimeout,
                                       operation: { try await channel.send(line) },
                                       onCancel: {
                                           if closeChannelOnCancel {
                                               await channel.close(code: "timeout", reason: "write interrupted")
                                           }
                                       })
        }
        writers[id] = writer
        do {
            try await withTaskCancellationHandler { try await writer.value } onCancel: { writer.cancel() }
        } catch {
            writers[id] = nil
            let stalled = stalledWrites.remove(id) != nil
            discard(id)
            throw stalled ? writeTimeout : error
        }
        writers[id] = nil
        if var watch = watches[id] {
            watch.writing = false
            watch.progressAt = .now
            watches[id] = watch
            // The write finished just as its watch gave up on it: it did not stall, watch on.
            if stalledWrites.remove(id) != nil {
                deadlines[id] = Task { await self.expireWithoutProgress(id) }
            }
        }
        stalledWrites.remove(id)
        return id
    }

    /// `deadline` is how long the request may go without progress (``Watch``), up to
    /// ``progressCeiling`` in all: a slow send that keeps moving is never cut by a wall clock.
    private func watch(id: String, stall: Duration) {
        let now = ContinuousClock.now
        let number = id.hasPrefix("m") ? Int(id.dropFirst()) : nil
        watches[id] = Watch(armedAt: now, progressAt: now, stall: stall, number: number, sent: channel.sentBytes)
        deadlines[id] = Task { await self.expireWithoutProgress(id) }
    }

    private func expireWithoutProgress(_ id: String) async {
        // While the write waits, sample the link's progress at least this often.
        let sample = Duration.milliseconds(250)
        while let watch = watches[id] {
            var due = min(watch.progressAt + watch.stall, watch.armedAt + Self.progressCeiling)
            if watch.writing { due = min(due, .now + min(sample, watch.stall)) }
            do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
            guard !Task.isCancelled, var current = watches[id] else { return }
            let now = ContinuousClock.now
            if current.writing, let sent = channel.sentBytes, sent != current.sent {
                current.sent = sent
                current.progressAt = now
                watches[id] = current
            }
            guard now - current.progressAt >= current.stall || now - current.armedAt >= Self.progressCeiling else {
                continue
            }
            if current.writing, let writer = writers[id] {
                stalledWrites.insert(id)
                writer.cancel()
                return
            }
            fail(id: id, error: LinkError(code: Self.replyTimeout, message: "reply timed out"))
            return
        }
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
        watches[id] = nil
        expected.remove(id)
        early[id] = nil
    }

    private func fail(id: String, error: any Error) {
        deadlines.removeValue(forKey: id)?.cancel()
        watches[id] = nil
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
                #endif
                if !chunk.isEmpty { lastReceivedAt = .now }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[buffer.startIndex..<newline]
                    buffer.removeSubrange(buffer.startIndex...newline)
                    await route(Data(line))
                }
            }
            await finish(LinkError(code: "closed", message: "daemon channel closed"))
        } catch {
            await finish(error)
        }
    }

    private func route(_ line: Data) async {
        guard !line.isEmpty else { return }
        sequence += 1
        let received = ReceivedLine(data: line, sequence: sequence)
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let id = object["id"] as? String else {
            await yieldEvent(received)
            return
        }
        deadlines.removeValue(forKey: id)?.cancel()
        progress(answered: id)
        if let continuation = pending.removeValue(forKey: id) {
            continuation.resume(returning: received)
        } else if expected.remove(id) != nil {
            early[id] = .success(received)
        } else if !(id.hasPrefix("m") || id.hasPrefix("r")) || Int(id.dropFirst()) == nil {
            await yieldEvent(received)
        }
    }

    /// A reply to `id` is progress for every request written after it.
    private func progress(answered id: String) {
        guard !watches.isEmpty else { return }
        let now = ContinuousClock.now
        if let watch = watches.removeValue(forKey: id), now - watch.armedAt >= watch.stall {
            outlivedFixedDeadline += 1
        }
        guard id.hasPrefix("m"), let number = Int(id.dropFirst()) else { return }
        for (other, var watch) in watches where (watch.number ?? 0) > number {
            watch.progressAt = now
            watches[other] = watch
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
        watches.removeAll()
        expected.removeAll()
        orderedContinuation.finish()
        await eventBuffer.finish()
    }
}
