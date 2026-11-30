import CmuxEgress
import CmuxNextCompat
import Foundation
import Network

/// One held unix-socket connection per acpmux socket for the app's own calls
/// (``AcpmuxStatusClient/call(socketPath:method:params:deadline:detailed:limit:requiredFeature:requiredCapability:)``):
/// one `initialize`, then each call is a request on it, its reply matched by id.
///
/// Why: every call opened a fresh connection and sent its own `initialize`. On Leo's Mac
/// (cosmic-gray, 2026-11-29 22:3xZ, NIGHTLY 1.0.0-nightly.4630842482301) the app's pid made 1583
/// `initialize` requests per 10 min, 2.6 a second, each a connection the daemon accepted, attributed
/// (`caller_stats.rs`), counted (`unused_exit.rs`) and gave a fan-out task (`fanout.rs`), beside 548
/// `_acpmux/status` calls. Leo: "we need to improve cmux".
///
/// Rules, each the one-shot call's own behavior kept:
/// - A call's deadline and its caller's cancel end that call alone (`$/cancel_request` is sent for
///   it). The line is given up only when it heard nothing for the whole call: a connection the
///   daemon stopped reading. The next call then opens a fresh one, as a one-shot call did.
/// - The daemon's close (a restart, an exit) fails the calls in flight with ``AcpmuxStatusClient/Failure/closed``,
///   as before; the next call connects again. A request whose bytes never left (the line ended
///   first) is sent once more on a fresh line: the daemon never read it.
/// - At most ``maxInFlight`` calls ride the line (the daemon serves 64 per connection,
///   `REQUEST_WORK_LIMIT`); more, a reply past ``AcpmuxCheckedLine/maxLine``, or `_acpmux/shutdown`
///   go one-shot.
/// - Unused for ``idleClose``, the line closes, so a daemon nothing uses still stops (`unused_exit.rs`).
/// - `CMUX_ACPMUX_ONE_SHOT_CALLS=1` sends every call one-shot, as before.
nonisolated actor AcpmuxHeldLine {
    /// Calls on one line at once.
    static let maxInFlight = 32
    /// A line with no call this long closes.
    static let idleClose: Duration = .seconds(20)
    /// A call this old that heard nothing on the line gives the line up.
    static let silentLine: Duration = .seconds(2)
    /// Methods that end with the connection they ran on, kept one-shot.
    static let oneShotMethods: Set<String> = ["_acpmux/shutdown"]

    static var enabled: Bool { ProcessInfo.processInfo.environment["CMUX_ACPMUX_ONE_SHOT_CALLS"] != "1" }

    private static let registry = Mutex<[String: AcpmuxHeldLine]>([:])

    /// The line of `socketPath`.
    static func line(socketPath: String) -> AcpmuxHeldLine {
        registry.withLock { lines in
            if let line = lines[socketPath] { return line }
            let line = AcpmuxHeldLine(socketPath: socketPath)
            lines[socketPath] = line
            return line
        }
    }

    /// Whether a call goes on the held line.
    static func carries(method: String, limit: Int) -> Bool {
        enabled && limit <= AcpmuxCheckedLine.maxLine && !oneShotMethods.contains(method)
    }

    /// One open connection and what its `initialize` answered.
    struct Open: Sendable {
        let connection: NWConnection
        let generation: Int
        let features: Set<String>
        let capabilities: Set<String>
    }

    private struct Pending {
        let generation: Int
        let started: ContinuousClock.Instant
        var written = false
        let continuation: CheckedContinuation<Data, any Error>
    }

    /// A request whose bytes never reached the daemon: safe to send again.
    struct Unsent: Error {}

    let socketPath: String
    private var open: Open?
    private var opening: Task<Open, any Error>?
    private var openingConnection: NWConnection?
    private var generation = 0
    private var nextId = 2
    private var pending: [Int: Pending] = [:]
    private var abandoned: Set<Int> = []
    private var idle: Task<Void, Never>?
    private var lastHeard = ContinuousClock.now
    /// Connections this line opened (each one `initialize`): tests and stats read it.
    private(set) var opens = 0

    init(socketPath: String) { self.socketPath = socketPath }

    /// An id for the next call, or nil when the line is full (the caller goes one-shot).
    func reserve() -> Int? {
        guard pending.count + reservedCount < Self.maxInFlight else { return nil }
        let id = nextId
        nextId += 1
        reservedCount += 1
        idle?.cancel()
        idle = nil
        return id
    }

    private var reservedCount = 0

    /// Sends `method` as request `id` and waits for its reply line. A request the line lost
    /// before its bytes left goes once more on a fresh line.
    func request(id: Int, method: String, params: [String: any Sendable],
                 requiredFeature: String?, requiredCapability: String?) async throws -> Data {
        defer { released() }
        do {
            return try await send(id: id, method: method, params: params,
                                  requiredFeature: requiredFeature, requiredCapability: requiredCapability)
        } catch is Unsent {
            return try await send(id: id, method: method, params: params,
                                  requiredFeature: requiredFeature, requiredCapability: requiredCapability)
        } catch let error as AcpmuxStatusClient.Failure where error == .closed && !abandoned.contains(id) {
            throw error
        }
    }

    private func released() {
        reservedCount -= 1
        abandoned.remove(nextIdFloor: nextId)
        scheduleIdleClose()
    }

    private func send(id: Int, method: String, params: [String: any Sendable],
                      requiredFeature: String?, requiredCapability: String?) async throws -> Data {
        if abandoned.contains(id) { throw CancellationError() }
        let open = try await connection()
        if let requiredFeature, !open.features.contains(requiredFeature) {
            throw AcpmuxStatusClient.Failure.unsupportedFeature(requiredFeature)
        }
        if let requiredCapability, !open.capabilities.contains(requiredCapability) {
            throw AcpmuxStatusClient.Failure.unsupportedFeature(requiredCapability)
        }
        if abandoned.contains(id) { throw CancellationError() }
        let frame: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        let bytes = try JSONSerialization.data(withJSONObject: frame) + Data([0x0A])
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = Pending(generation: open.generation, started: .now, continuation: continuation)
            open.connection.send(content: bytes, completion: .contentProcessed { [weak self] error in
                // task-owner: one hop to the line's actor; ends when it marks the request
                Task { await self?.wrote(id: id, generation: open.generation, error: error) }
            })
        }
    }

    private func wrote(id: Int, generation: Int, error: NWError?) {
        guard var entry = pending[id], entry.generation == generation else { return }
        if error != nil {
            pending[id] = nil
            entry.continuation.resume(throwing: Unsent())
            if open?.generation == generation { drop(generation) }
            return
        }
        entry.written = true
        pending[id] = entry
    }

    /// The caller's deadline passed or it was cancelled: answer it now, tell the daemon, and give
    /// the line up if it heard nothing for the whole call.
    func abandon(id: Int) {
        abandoned.insert(id)
        guard let entry = pending.removeValue(forKey: id) else { return }
        entry.continuation.resume(throwing: CancellationError())
        if let open, open.generation == entry.generation {
            let silent = lastHeard < entry.started && ContinuousClock.now - entry.started >= Self.silentLine
            if silent {
                drop(entry.generation)
            } else if entry.written,
                      let cancel = try? JSONSerialization.data(withJSONObject: [
                          "jsonrpc": "2.0", "method": "$/cancel_request", "params": ["id": id],
                      ] as [String: Any]) {
                open.connection.send(content: cancel + Data([0x0A]), completion: .idempotent)
            }
        }
    }

    // MARK: - Connection

    private func connection() async throws -> Open {
        if let open { return open }
        if let opening { return try await opening.value }
        generation += 1
        let generation = generation
        let connection = CmuxEgress.connection(to: try AcpmuxStatusClient.unixEndpoint(socketPath), using: .tcp,
                                               site: "CmuxNextAgentPane.AcpmuxHeldLine")
        openingConnection = connection
        // task-owner: the line keeps it in `opening`; `drop` cancels its connection
        let task = Task<(Open, Data), any Error> {
            try await Self.handshake(connection, generation: generation)
        }
        let shared = Task<Open, any Error> { try await task.value.0 }  // task-owner: kept in `opening`
        opening = shared
        do {
            let (open, leftover) = try await task.value
            opening = nil
            openingConnection = nil
            guard self.generation == generation else { connection.cancel(); throw AcpmuxStatusClient.Failure.closed }
            self.open = open
            opens += 1
            lastHeard = .now
            read(open, leftover: leftover)
            return open
        } catch {
            if self.generation == generation {
                opening = nil
                openingConnection = nil
            }
            connection.cancel()
            throw error
        }
    }

    /// Starts `connection` and sends `initialize`; its reply's features and the bytes read past it.
    private static func handshake(_ connection: NWConnection, generation: Int) async throws -> (Open, Data) {
        try await AcpmuxStatusClient.start(connection)
        let hello: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": 1, "clientInfo": ["name": "cmux-next-agent-pane", "version": "1"],
                       "clientCapabilities": [:]] as [String: Any],
        ]
        try await AcpmuxStatusClient.send(try JSONSerialization.data(withJSONObject: hello) + Data([0x0A]), on: connection)
        var buffer = Data()
        while true {  // wakeup-allow: each pass awaits socket data; EOF, error or the caller's deadline (drop) ends it
            guard let chunk = try await AcpmuxStatusClient.receive(on: connection) else { throw AcpmuxStatusClient.Failure.closed }
            buffer += chunk
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                guard let result = try AcpmuxStatusClient.detailedReply(to: 1, in: line) else { continue }
                let meta = (result["_meta"] as? [String: Any])?["acpmux"] as? [String: Any]
                let open = Open(connection: connection, generation: generation,
                                features: Set(meta?["features"] as? [String] ?? []),
                                capabilities: Set(meta?["capabilities"] as? [String] ?? []))
                return (open, buffer)
            }
            if buffer.count > AcpmuxCheckedLine.maxLine { throw AcpmuxStatusClient.Failure.rpc("initialize reply too large") }
        }
    }

    /// Reads `open` until it ends, handing each reply to its call.
    private func read(_ open: Open, leftover: Data) {
        let generation = open.generation
        // task-owner: ends at the connection's EOF or error; `drop` cancels the connection
        Task.detached { [weak self] in
            var buffer = leftover
            do {
                while true {  // wakeup-allow: each pass awaits socket data; EOF or error ends it
                    while let newline = buffer.firstIndex(of: 0x0A) {
                        let line = Data(buffer[buffer.startIndex..<newline])
                        buffer.removeSubrange(buffer.startIndex...newline)
                        guard let self else { return }
                        await self.heard(line, generation: generation)
                    }
                    if buffer.count > AcpmuxCheckedLine.maxLine { break }
                    guard let chunk = try await AcpmuxStatusClient.receive(on: open.connection) else { break }
                    buffer += chunk
                    await self?.heardBytes(generation: generation)
                }
            } catch {}
            await self?.drop(generation)
        }
    }

    private func heardBytes(generation: Int) {
        if open?.generation == generation { lastHeard = .now }
    }

    private func heard(_ line: Data, generation: Int) {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let id = (object["id"] as? NSNumber)?.intValue,
              let entry = pending[id], entry.generation == generation else { return }
        pending[id] = nil
        entry.continuation.resume(returning: line)
    }

    /// Ends the connection of `generation`: its calls fail as closed (one never written as
    /// ``Unsent``), and the next call connects again.
    private func drop(_ generation: Int) {
        if let open, open.generation == generation {
            open.connection.cancel()
            self.open = nil
        } else if self.generation == generation, let openingConnection {
            openingConnection.cancel()
            self.openingConnection = nil
            opening = nil
        }
        for (id, entry) in pending where entry.generation == generation {
            pending[id] = nil
            entry.continuation.resume(throwing: entry.written ? AcpmuxStatusClient.Failure.closed : Unsent())
        }
    }

    /// The daemon on this socket was stopped or replaced: the next call connects to the new one.
    func reset() {
        drop(generation)
    }

    private func scheduleIdleClose() {
        guard pending.isEmpty, reservedCount == 0, open != nil, idle == nil else { return }
        let generation = generation
        // task-owner: kept in `idle`; the next call's `reserve` cancels it
        idle = Task { [weak self] in
            // wakeup-allow: one-shot idle close of a held line; the next call cancels it
            try? await Task.sleep(for: Self.idleClose)
            guard !Task.isCancelled else { return }
            await self?.closeIfIdle(generation)
        }
    }

    private func closeIfIdle(_ generation: Int) {
        idle = nil
        guard pending.isEmpty, reservedCount == 0 else { return }
        drop(generation)
    }
}

private extension Set where Element == Int {
    /// Forgets abandoned ids once no call can still hold them (all are below `nextIdFloor` and
    /// none is reserved).
    mutating func remove(nextIdFloor: Int) {
        if count > 4 * AcpmuxHeldLine.maxInFlight { removeAll() }
    }
}
