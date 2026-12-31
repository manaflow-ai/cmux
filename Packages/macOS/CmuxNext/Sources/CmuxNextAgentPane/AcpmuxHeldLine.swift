import CmuxEgress
import CmuxNextCompat
import CmuxNextWakeups
import Foundation
import Network

/// One held unix-socket connection per acpmux socket for the app's own calls
/// (``AcpmuxStatusClient/call(socketPath:method:params:deadline:detailed:limit:requiredFeature:requiredCapability:)``):
/// one `initialize`, then each call is one request on it, its reply matched by id.
///
/// Why: every call opened a fresh connection and sent its own `initialize`. On cosmic-gray
/// (2026-11-29) the app's pid sent 1583 `initialize` per 10 min, 2.6 a second, each a connection
/// the daemon accepted, attributed (`caller_stats.rs`) and gave a fan-out slot (`fanout.rs`).
/// Leo: "we need to improve cmux".
///
/// Kept from the one-shot call:
/// - A call's deadline or its caller's cancel ends that call alone; the daemon gets `$/cancel_request`.
///   The line itself is retired only when it heard nothing for the whole call (at least
///   ``silentLine``): a daemon that stopped reading it. The next call connects again; the calls
///   already on the retired line keep it until they are answered or it closes.
/// - A reply typed `daemon.restarting` (`shutdown_drain.rs`: cut before its answer, retryable)
///   retires the line and sends the call once more on a fresh one.
/// - A handshake unanswered for ``handshakeBound`` gives that connection up.
/// - The daemon's close (a restart, an exit) fails the calls already sent with
///   ``AcpmuxStatusClient/Failure/closed``; the next call connects again. A call that never got
///   its bytes out (it waited for the handshake, or the send failed) goes once more on a fresh line.
/// - ``maxInFlight`` calls at most ride the line (the daemon serves 64 per connection); more, a
///   reply limit past ``AcpmuxCheckedLine/maxLine``, and `_acpmux/shutdown` stay one-shot.
/// - Unused for ``idleClose``, the line closes, so an unused daemon still stops (`unused_exit.rs`).
/// - `CMUX_ACPMUX_ONE_SHOT_CALLS=1` sends every call one-shot, as before.
actor AcpmuxHeldLine {
    nonisolated static let maxInFlight = 32
    nonisolated static let idleClose: Duration = .seconds(20)
    nonisolated static let silentLine: Duration = .seconds(2)
    /// A loaded daemon can take seconds to answer `initialize`; past this the connection is given up.
    nonisolated static let handshakeBound: Duration = .seconds(10)
    nonisolated static let oneShotMethods: Set<String> = ["_acpmux/shutdown"]

    nonisolated static let enabled = ProcessInfo.processInfo.environment["CMUX_ACPMUX_ONE_SHOT_CALLS"] != "1"

    nonisolated private static let registry = Mutex<[String: AcpmuxHeldLine]>([:])

    /// The held line of `socketPath`.
    nonisolated static func line(socketPath: String) -> AcpmuxHeldLine {
        registry.withLock { lines in
            if let line = lines[socketPath] { return line }
            let line = AcpmuxHeldLine(socketPath: socketPath)
            lines[socketPath] = line
            return line
        }
    }

    /// Whether a call of `method` with reply cap `limit` goes on the held line.
    nonisolated static func carries(method: String, limit: Int) -> Bool {
        enabled && limit <= AcpmuxCheckedLine.maxLine && !oneShotMethods.contains(method)
    }

    /// An open connection and what its `initialize` advertised.
    nonisolated private struct Open {
        let connection: NWConnection
        let generation: Int
        let features: Set<String>
        let capabilities: Set<String>
    }

    nonisolated private struct Opening {
        let connection: NWConnection
        let generation: Int
        let started: ContinuousClock.Instant
        let timer: Task<Void, Never>
    }

    nonisolated private struct Pending {
        let generation: Int
        let started: ContinuousClock.Instant
        /// A `daemon.restarting` reply sends it again (first attempt only).
        let retriesRestart: Bool
        let continuation: CheckedContinuation<Data, any Error>
    }

    /// The request never reached the daemon: safe to send once more.
    nonisolated private struct Unsent: Error {}

    let socketPath: String
    private var open: Open?
    private var opening: Opening?
    private var waiters: [Int: CheckedContinuation<Void, any Error>] = [:]
    private var generation = 0
    private var nextId = 2
    private var live: Set<Int> = []
    private var abandoned: Set<Int> = []
    private var pending: [Int: Pending] = [:]
    /// Lines no new call rides, kept open for the calls already on them.
    private var retired: [Int: NWConnection] = [:]
    private var idle: Task<Void, Never>?
    private var lastHeard = ContinuousClock.now
    /// Connections this line opened, one `initialize` each.
    private(set) var opens = 0

    init(socketPath: String) { self.socketPath = socketPath }

    /// An id for the next call, nil when the line is full (the call goes one-shot).
    func reserve() -> Int? {
        guard live.count < Self.maxInFlight else { return nil }
        let id = nextId
        nextId += 1
        live.insert(id)
        idle?.cancel()
        idle = nil
        return id
    }

    /// Sends `method` as request `id` (from ``reserve()``) and returns its reply line.
    func request(id: Int, method: String, params: [String: any Sendable],
                 requiredFeature: String?, requiredCapability: String?) async throws -> Data {
        defer {
            live.remove(id)
            abandoned.remove(id)
            scheduleIdleClose()
        }
        do {
            return try await attempt(id: id, method: method, params: params, retriesRestart: true,
                                     requiredFeature: requiredFeature, requiredCapability: requiredCapability)
        } catch is Unsent {
            do {
                return try await attempt(id: id, method: method, params: params, retriesRestart: false,
                                         requiredFeature: requiredFeature, requiredCapability: requiredCapability)
            } catch is Unsent {
                throw AcpmuxStatusClient.Failure.closed
            }
        }
    }

    private func attempt(id: Int, method: String, params: [String: any Sendable], retriesRestart: Bool,
                         requiredFeature: String?, requiredCapability: String?) async throws -> Data {
        let open = try await connected(id: id)
        if abandoned.contains(id) { throw CancellationError() }
        if let requiredFeature, !open.features.contains(requiredFeature) {
            throw AcpmuxStatusClient.Failure.unsupportedFeature(requiredFeature)
        }
        if let requiredCapability, !open.capabilities.contains(requiredCapability) {
            throw AcpmuxStatusClient.Failure.unsupportedFeature(requiredCapability)
        }
        let frame: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        let bytes = try JSONSerialization.data(withJSONObject: frame) + Data([0x0A])
        let generation = open.generation
        let connection = open.connection
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = Pending(generation: generation, started: .now, retriesRestart: retriesRestart,
                                  continuation: continuation)
            connection.send(content: bytes, completion: .contentProcessed { error in
                guard error != nil else { return }
                // task-owner: one hop to the line's actor; it fails the request and returns
                Task { await self.sendFailed(id: id, generation: generation) }
            })
        }
    }

    private func sendFailed(id: Int, generation: Int) {
        if let entry = pending[id], entry.generation == generation {
            pending[id] = nil
            entry.continuation.resume(throwing: Unsent())
        }
        drop(generation)
    }

    /// The caller of `id` passed its deadline or was cancelled: answer it now, tell the daemon,
    /// and retire the line when it heard nothing since the call began.
    func abandon(id: Int) {
        guard live.contains(id) else { return }
        abandoned.insert(id)
        if let waiter = waiters.removeValue(forKey: id) {
            waiter.resume(throwing: CancellationError())
            if let opening, ContinuousClock.now - opening.started >= Self.silentLine { drop(opening.generation) }
            return
        }
        guard let entry = pending.removeValue(forKey: id) else { return }
        entry.continuation.resume(throwing: CancellationError())
        let generation = entry.generation
        let isOpen = open?.generation == generation
        if isOpen, lastHeard < entry.started, ContinuousClock.now - entry.started >= Self.silentLine {
            retire(generation)
        } else if let connection = isOpen ? open?.connection : retired[generation],
                  let cancel = try? JSONSerialization.data(withJSONObject: [
                      "jsonrpc": "2.0", "method": "$/cancel_request", "params": ["id": id],
                  ] as [String: Any]) {
            connection.send(content: cancel + Data([0x0A]), completion: .idempotent)
        }
        closeIfRetiredAndDone(generation)
    }

    /// The daemon on this socket was stopped or replaced: the next call connects again.
    func reset() {
        if let open { drop(open.generation) }
        if let opening { drop(opening.generation) }
    }

    // MARK: - Connection

    /// The open line, connecting (one `initialize`) when there is none.
    private func connected(id: Int) async throws -> Open {
        if let open { return open }
        if abandoned.contains(id) { throw CancellationError() }
        if opening == nil { try connect() }
        try await withCheckedThrowingContinuation { waiters[id] = $0 }
        guard let open else { throw Unsent() }
        return open
    }

    private func connect() throws {
        let endpoint = try AcpmuxStatusClient.unixEndpoint(socketPath)
        generation += 1
        let generation = generation
        let connection = CmuxEgress.connection(to: endpoint, using: .tcp, site: "CmuxNextAgentPane.AcpmuxHeldLine")
        // task-owner: kept in `opening`; the handshake's end or `drop` cancels it
        let timer = Task {
            // wakeup-allow: one-shot bound on a handshake; its answer cancels it
            try? await Task.sleep(for: Self.handshakeBound)
            guard !Task.isCancelled else { return }
            if self.opening?.generation == generation { self.drop(generation) }
        }
        opening = Opening(connection: connection, generation: generation, started: .now, timer: timer)
        // task-owner: the handshake; `drop` cancels its connection, which ends it
        Task.detached(priority: WorkPriority.userVisible.taskPriority) {
            let result: Result<Hello, any Error>
            do { result = .success(try await Self.handshake(connection)) } catch { result = .failure(error) }
            await self.handshook(generation: generation, connection: connection, result: result)
        }
    }

    private func handshook(generation: Int, connection: NWConnection, result: Result<Hello, any Error>) {
        guard let opening, opening.generation == generation else {
            connection.cancel()
            return  // dropped while opening: `drop` answered its waiters
        }
        opening.timer.cancel()
        self.opening = nil
        let waiting = waiters
        waiters = [:]
        switch result {
        case .success(let hello):
            let open = Open(connection: connection, generation: generation,
                            features: Set(hello.features), capabilities: Set(hello.capabilities))
            self.open = open
            opens += 1
            lastHeard = .now
            read(open, leftover: hello.leftover)
            for waiter in waiting.values { waiter.resume() }
            scheduleIdleClose()
        case .failure(let error):
            connection.cancel()
            for waiter in waiting.values { waiter.resume(throwing: error) }
        }
    }

    /// Reads `open` until it ends, handing each reply to its call.
    private func read(_ open: Open, leftover: Data) {
        let generation = open.generation
        let connection = open.connection
        // task-owner: ends at the connection's EOF or error; `drop` cancels the connection
        Task.detached(priority: WorkPriority.userVisible.taskPriority) {
            var buffer = leftover
            do {
                while true {  // wakeup-allow: each pass awaits socket data; EOF or error ends it
                    var lines: [Data] = []
                    while let newline = buffer.firstIndex(of: 0x0A) {
                        lines.append(Data(buffer[buffer.startIndex..<newline]))
                        buffer.removeSubrange(buffer.startIndex...newline)
                    }
                    if !lines.isEmpty { await self.heard(lines, generation: generation) }
                    if buffer.count > AcpmuxCheckedLine.maxLine { break }
                    guard let chunk = try await AcpmuxStatusClient.receive(on: connection) else { break }
                    buffer += chunk
                    await self.heardBytes(generation: generation)
                }
            } catch {}
            await self.drop(generation)
        }
    }

    private func heardBytes(generation: Int) {
        if open?.generation == generation { lastHeard = .now }
    }

    private func heard(_ lines: [Data], generation: Int) {
        for line in lines {
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  object["method"] == nil,  // the daemon's own requests and notifications
                  let id = (object["id"] as? NSNumber)?.intValue,
                  let entry = pending[id], entry.generation == generation else { continue }
            pending[id] = nil
            if entry.retriesRestart, Self.restarting(object) {
                // Cut before its answer by a daemon going away: once more on a fresh line.
                retire(generation)
                entry.continuation.resume(throwing: Unsent())
            } else {
                entry.continuation.resume(returning: line)
            }
        }
        closeIfRetiredAndDone(generation)
    }

    nonisolated private static func restarting(_ reply: [String: Any]) -> Bool {
        ((reply["error"] as? [String: Any])?["data"] as? [String: Any])?["errorKind"] as? String == "daemon.restarting"
    }

    /// No new call rides `generation`; its connection stays for the calls already on it.
    private func retire(_ generation: Int) {
        guard let open, open.generation == generation else { return }
        self.open = nil
        idle?.cancel()
        idle = nil
        retired[generation] = open.connection
        closeIfRetiredAndDone(generation)
    }

    private func closeIfRetiredAndDone(_ generation: Int) {
        guard let connection = retired[generation],
              !pending.values.contains(where: { $0.generation == generation }) else { return }
        retired[generation] = nil
        connection.cancel()
    }

    /// Ends the connection of `generation`: requests sent on it fail as closed, ones waiting for
    /// its handshake go again on the next one.
    private func drop(_ generation: Int) {
        if let open, open.generation == generation {
            open.connection.cancel()
            self.open = nil
            idle?.cancel()
            idle = nil
        }
        if let connection = retired.removeValue(forKey: generation) { connection.cancel() }
        if let opening, opening.generation == generation {
            opening.timer.cancel()
            opening.connection.cancel()
            self.opening = nil
            let waiting = waiters
            waiters = [:]
            for waiter in waiting.values { waiter.resume(throwing: Unsent()) }
        }
        for (id, entry) in pending where entry.generation == generation {
            pending[id] = nil
            entry.continuation.resume(throwing: AcpmuxStatusClient.Failure.closed)
        }
    }

    private func scheduleIdleClose() {
        guard live.isEmpty, let open, idle == nil else { return }
        let generation = open.generation
        // task-owner: kept in `idle`; the next `reserve` or `drop` cancels it
        idle = Task {
            // wakeup-allow: one-shot idle close of a held line; the next call cancels it
            try? await Task.sleep(for: Self.idleClose)
            guard !Task.isCancelled else { return }
            self.closeIfIdle(generation)
        }
    }

    private func closeIfIdle(_ generation: Int) {
        idle = nil
        guard live.isEmpty else { return }
        drop(generation)
    }
}
