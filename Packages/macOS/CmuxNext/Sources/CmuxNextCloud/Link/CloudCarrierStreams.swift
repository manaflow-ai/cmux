public import CmuxNextDaemon
public import Foundation
import CmuxNextCompat

/// The signed-in account's desktop carrier dials (``CloudCarrierDial/Connector`` built with these): each
/// dial child still dialing and each open stream is held here until it closes, so a sign-out, an account
/// or team switch, and Cloud turned off by policy end them all at once (``endAll()``), which the desktop
/// pane reads as a remote close. Each end is also a fence: an open whose connector was made before it,
/// waiting for its token, dialing, or started later, fails as closed instead of giving a live stream.
public nonisolated final class CloudCarrierStreams: Sendable {
    private struct State {
        var generation = 0
        var machineGenerations: [String: Int] = [:]
        var nextID = 0
        var stops: [Int: Held] = [:]
        var hubs: [URL: CloudCarrierHub] = [:]
    }

    private struct Held {
        let machine: String
        let stop: @Sendable () -> Void
        let machineStop: (@Sendable () async -> Void)?
    }

    private let state = Mutex(State())

    public init() {}

    /// The generation a connector made now belongs to; ``endAll()`` moves past it.
    public var generation: Int { state.withLock { $0.generation } }

    /// The generation of one machine's carrier links. Ending one machine fences only its own
    /// in-flight opens and held streams, so another machine keeps streaming.
    public func generation(for machine: String) -> Int {
        state.withLock { $0.machineGenerations[Self.key(machine)] ?? 0 }
    }

    /// The one carrier supervisor hub of `cli` for this account's serves (``CloudCarrierHub``), made at the first
    /// ask; nil when `CMUX_CARRIER_SUPERVISE_HUB=0` keeps one `carrier supervise` per serve.
    func hub(cli: URL) -> CloudCarrierHub? {
        guard CloudCarrierHub.enabled else { return nil }
        return state.withLock { state in
            if let hub = state.hubs[cli] { return hub }
            let hub = CloudCarrierHub(cli: cli)
            state.hubs[cli] = hub
            return hub
        }
    }

    /// How many dials and streams are held now.
    var count: Int { state.withLock { $0.stops.count } }

    /// Fences every open of the generation so far at once, then ends each held child and stream off the
    /// caller's thread (a stream's close reaps its child). The task finishes when all have ended.
    @discardableResult
    public func endAll() -> Task<Void, Never> {
        let stops: [@Sendable () -> Void] = state.withLock { state in
            state.generation += 1
            defer { state.stops = [:] }
            return state.stops.values.map { $0.stop }
        }
        // task-owner: one pass over the stops taken above; each is a kill or an idempotent close.
        return Task.detached(priority: .userInitiated) {
            for stop in stops { stop() }
        }
    }

    /// Fences and closes only the carrier links to `machine`, while leaving every other machine
    /// and the account generation alone. A connector made before this end refuses its next open.
    @discardableResult
    public func end(machine: String) -> Task<Void, Never> {
        let key = Self.key(machine)
        let stops: [@Sendable () async -> Void] = state.withLock { state in
            state.machineGenerations[key, default: 0] += 1
            let ids = state.stops.compactMap { id, held in held.machine == key ? id : nil }
            return ids.compactMap { state.stops.removeValue(forKey: $0).map { held in
                held.machineStop ?? { held.stop() }
            } }
        }
        return Task.detached(priority: .userInitiated) {
            for stop in stops { await stop() }
        }
    }

    /// Holds `stop` for an open of `generation` until ``release(_:)``; nil, with `stop` run at once,
    /// when an end came after that generation.
    func hold(generation: Int, machine: String, machineGeneration: Int,
              stop: @escaping @Sendable () -> Void,
              machineStop: (@Sendable () async -> Void)? = nil) -> Int? {
        let key = Self.key(machine)
        let id: Int? = state.withLock { state in
            guard state.generation == generation, (state.machineGenerations[key] ?? 0) == machineGeneration else { return nil }
            state.nextID += 1
            state.stops[state.nextID] = Held(machine: key, stop: stop, machineStop: machineStop)
            return state.nextID
        }
        if id == nil { stop() }
        return id
    }

    /// The held open `id` has a new stop (its dial child became an open stream); false, with `stop`
    /// run at once, when an end took it first.
    func replace(_ id: Int, stop: @escaping @Sendable () -> Void) -> Bool {
        let held = state.withLock { state in
            guard let held = state.stops[id] else { return false }
            state.stops[id] = Held(machine: held.machine, stop: stop, machineStop: held.machineStop)
            return true
        }
        if !held { stop() }
        return held
    }

    func release(_ id: Int) {
        state.withLock { _ = $0.stops.removeValue(forKey: id) }
    }

    private static func key(_ machine: String) -> String { machine.lowercased() }
}

/// One desktop stream of ``CloudCarrierDial/Connector/open()``: the bridge's reads and sends, and a close
/// that ends its child and leaves ``CloudCarrierStreams``.
public nonisolated final class CloudCarrierStream: Sendable {
    private let stream: DaemonBridgeStream
    private let release: @Sendable () -> Void

    init(stream: DaemonBridgeStream, release: @escaping @Sendable () -> Void = {}) {
        (self.stream, self.release) = (stream, release)
    }

    /// The next bytes from the machine, in order; nil once the stream ended (a remote close, or ``CloudCarrierStreams/endAll()``).
    public func read() async -> Data? { await stream.read() }

    /// Writes `data`; throws once the stream closed.
    public func send(_ data: Data) async throws { try await stream.send(data) }

    /// Ends the stream and its child. Idempotent.
    public func close() {
        stream.close()
        release()
    }

    deinit { close() }
}

/// What a session's carrier supervisor is to ``CloudCarrierServe``: its own `cmux carrier supervise` child, or its
/// session in the app's one `cmux carrier supervise-hub` (``CloudCarrierHub``). The same lines either way
/// (cmux-tui `carrier/supervise.rs`).
package protocol CloudCarrierSupervisor: AnyObject, Sendable {
    /// The supervisor's stderr lines; they end once it exited.
    var stderrLines: AsyncStream<String> { get }
    /// Why it ended, for a status that is not its own clean exit (a usage refusal, a panic).
    var stderrText: String { get }
    @discardableResult func writeInput(line: String, patience: Duration) -> Bool
    /// The end of its stdin: a stop.
    func closeInput()
    func waitForExit() async -> Int32
}

extension CloudCarrierSupervisor {
    @discardableResult func writeInput(line: String) -> Bool { writeInput(line: line, patience: .milliseconds(500)) }
}

extension ChildProcess: CloudCarrierSupervisor {}

extension CloudCarrierDial.Connector {
    /// The supervisor of a serve on `socket`: a session on ``hub`` (one process for every serve, not one per
    /// machine), or its own `carrier supervise` child without one.
    func startSupervisor(socket: String) throws -> any CloudCarrierSupervisor {
        if let hub { return try hub.open(machine: dial.machine, socket: socket) }
        let child = ChildProcess(executable: cli, arguments: dial.superviseArguments(socket: socket))
        try child.startHoldingInput()
        return child
    }
}

/// Every Cloud session's carrier supervisor in one process: the app starts one `cmux carrier supervise-hub` per
/// bundled CLI and opens a session on it for each ``CloudCarrierServe``, instead of one `carrier supervise` per
/// machine it knows (Leo's NIGHTLY ran 88 of them on 2026-11-29, one per Cloud machine, each with its serve child).
/// ``CloudCarrierStreams`` owns the account's hub (``CloudCarrierStreams/hub(cli:)``). The hub starts at the first open and its stdin closes when its last session ended, so an app with no Cloud
/// link runs none. A hub that exits ends every session on it; each serve's next connect opens a session on a new
/// hub. `CMUX_CARRIER_SUPERVISE_HUB=0` keeps one `carrier supervise` per session.
package final class CloudCarrierHub: Sendable {
    /// Whether serves open hub sessions (the default) or start their own supervisor.
    package static var enabled: Bool { ProcessInfo.processInfo.environment["CMUX_CARRIER_SUPERVISE_HUB"] != "0" }

    /// The hub's argv after the bundled CLI (cmux-tui/spec/fixtures/carrier-child-argv.json).
    package static let arguments = ["carrier", "supervise-hub"]

    private struct State {
        var current: Instance?
        var lastSession: UInt64 = 0
    }

    private let cli: URL
    private let arguments: [String]
    private let state = Mutex(State())

    /// `arguments`: tests pass a stand-in hub.
    package init(cli: URL, arguments: [String] = CloudCarrierHub.arguments) {
        self.cli = cli
        self.arguments = arguments
    }

    /// The hub process now running, if any (tests count it).
    package var processID: Int32? { state.withLock { $0.current?.process.pid } }

    /// A new session on the running hub (started when none runs) for `machine`'s serve on `socket`. Throws when
    /// the hub cannot start or does not take the open.
    package func open(machine: String, socket: String) throws -> CloudCarrierHubSession {
        // Registered under the hub's lock, so a reap of its last session cannot close the hub this one opens on.
        let (instance, id, session) = try state.withLock { state -> (Instance, UInt64, CloudCarrierHubSession) in
            let instance: Instance
            if let current = state.current {
                instance = current
            } else {
                instance = try Instance(cli: cli, arguments: arguments, idle: { [weak self] in self?.reap($0) })
                state.current = instance
            }
            state.lastSession &+= 1
            let id = state.lastSession
            let session = CloudCarrierHubSession(id: id, instance: instance)
            instance.sessions.withLock { $0[id] = session }
            return (instance, id, session)
        }
        // Written before the session is handed out, so its first line follows its open.
        guard let open = CloudCarrierHubSession.line(["open": id, "machine": machine, "socket": socket]),
              instance.process.writeInput(line: open, patience: .seconds(2)) else {
            instance.sessions.withLock { _ = $0.removeValue(forKey: id) }
            session.finish(code: ChildProcess.notRun, why: "cmux carrier supervise-hub did not take the session's open")
            throw CloudLinkError.helperNotRunning(reason: "cmux carrier supervise-hub did not take the session's open")
        }
        return session
    }

    /// The hub's last session ended: its stdin closes, so it exits, unless a session opened meanwhile.
    private func reap(_ instance: Instance) {
        let idle = state.withLock { state -> Bool in
            guard state.current === instance, instance.sessions.withLock(\.isEmpty) else { return false }
            state.current = nil
            return true
        }
        if idle { instance.process.closeInput() }
    }

    /// One hub process and the sessions on it.
    final class Instance: Sendable {
        let process: ChildProcess
        let sessions = Mutex<[UInt64: CloudCarrierHubSession]>([:])

        init(cli: URL, arguments: [String], idle: @escaping @Sendable (Instance) -> Void) throws {
            process = ChildProcess(executable: cli, arguments: arguments, stderrBuffer: 65_536)
            try process.startHoldingInput()
            // task-owner: ends with the hub's stderr and its exit
            Task { [self, lines = process.stderrLines] in
                for await line in lines { route(line, idle: idle) }
                let status = await process.waitForExit()
                let ended = sessions.withLock { sessions in defer { sessions = [:] }; return Array(sessions.values) }
                for session in ended { session.finish(code: status, why: nil) }
                idle(self)
            }
        }

        private func route(_ text: String, idle: @Sendable (Instance) -> Void) {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return }
            if let id = object["from"] as? UInt64, let line = object["line"] as? String {
                sessions.withLock { $0[id] }?.yield(line)
            } else if let id = object["exited"] as? UInt64 {
                end(id, code: (object["code"] as? NSNumber)?.int32Value ?? 0, why: nil, idle: idle)
            } else if let id = object["refused"] as? UInt64 {
                end(id, code: 64, why: "cmux carrier supervise-hub refused the session: \(object["why"] as? String ?? "")", idle: idle)
            }
        }

        private func end(_ id: UInt64, code: Int32, why: String?, idle: @Sendable (Instance) -> Void) {
            let (session, empty) = sessions.withLock { sessions in (sessions.removeValue(forKey: id), sessions.isEmpty) }
            session?.finish(code: code, why: why)
            if empty { idle(self) }
        }
    }
}

/// One session's supervisor in the hub (``CloudCarrierHub``): its lines in and out, tagged with its id.
package final class CloudCarrierHubSession: CloudCarrierSupervisor {
    private struct State {
        var inputOpen = true
        var exit: Int32?
        var why: String?
        var waiters: [CheckedContinuation<Int32, Never>] = []
    }

    let id: UInt64
    private let instance: CloudCarrierHub.Instance
    package let stderrLines: AsyncStream<String>
    private let continuation: AsyncStream<String>.Continuation
    private let state = Mutex(State())

    init(id: UInt64, instance: CloudCarrierHub.Instance) {
        self.id = id
        self.instance = instance
        // Far past a session's burst (a supervisor says a few lines per connect): a dropped `resume` would leave
        // a connect waiting out its deadline.
        (stderrLines, continuation) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .bufferingNewest(4_096))
    }

    package var stderrText: String {
        if let why = state.withLock(\.why) { return why }
        return instance.process.isRunning ? "" : instance.process.stderrText
    }

    @discardableResult
    package func writeInput(line: String, patience: Duration) -> Bool {
        guard state.withLock({ $0.inputOpen && $0.exit == nil }), let tagged = Self.line(["to": id, "line": line]) else { return false }
        return instance.process.writeInput(line: tagged, patience: patience)
    }

    package func closeInput() {
        let open = state.withLock { state in defer { state.inputOpen = false }; return state.inputOpen && state.exit == nil }
        if open { instance.process.writeInput(line: #"{"close":\#(id)}"#) }
    }

    package func waitForExit() async -> Int32 {
        await withCheckedContinuation { waiter in
            let done = state.withLock { state -> Int32? in
                if let exit = state.exit { return exit }
                state.waiters.append(waiter)
                return nil
            }
            if let done { waiter.resume(returning: done) }
        }
    }

    func yield(_ line: String) { continuation.yield(line) }

    /// The supervisor returned (`code`), was refused (`why`), or the hub exited: its lines end and its exit waiters resume.
    func finish(code: Int32, why: String?) {
        let waiters = state.withLock { state -> [CheckedContinuation<Int32, Never>] in
            guard state.exit == nil else { return [] }
            state.exit = code
            state.why = why
            defer { state.waiters = [] }
            return state.waiters
        }
        continuation.finish()
        for waiter in waiters { waiter.resume(returning: code) }
    }

    static func line(_ object: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(object), let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
