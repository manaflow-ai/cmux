import CmuxTelemetryUplink
import Foundation

/// One load of one Mac's Workspaces list, phase by phase: the measurement the Perf dashboard
/// (Settings → Developer → Performance), the Developer row, the list-fetch telemetry and the
/// fetch benches all read, so they never disagree about where a slow list spent its time.
///
/// Every time is milliseconds since the attempt's origin (``ConnectTimeline``: the launch, or the
/// return to the front), measured on the monotonic clock. A step that did not happen is nil.
/// Nothing here names a workspace, a title, a path or a Mac: the Mac is the phone's own opaque id.
public struct WorkspaceListLoad: Sendable, Codable, Equatable, Identifiable {
    public enum Kind: String, Sendable, Codable, CaseIterable {
        /// The first list of a Mac since the process started.
        case cold
        /// A list read again after the link or the daemon channel came back.
        case reconnect
        /// A list read again on a person's pull to refresh.
        case refresh
    }

    public enum Outcome: String, Sendable, Codable, CaseIterable {
        case inProgress = "in_progress"
        /// Every page read and applied.
        case complete
        /// Some rows shown, the rest never came (the channel went, a newer load took over).
        case partial
        case failed
        /// The Mac answered with a refusal (pairing, host not answering).
        case refused
    }

    /// The capability words the phone and the Mac both spoke on this load's channel.
    public enum Capability: String, Sendable, Codable, CaseIterable {
        case deflate = "deflate-v1"
        case omitEmpty = "list-workspaces-omit-empty-v1"
        case slim = "list-workspaces-slim-v1"
        case pages = "list-workspaces-page-v1"
    }

    /// One request on the daemon channel: the setup batch, each list page, or one of the reads
    /// that hold "Updating…" (`list-personal`, `sidebar_layout.get`, `sidebar.get`).
    public struct Request: Sendable, Codable, Equatable {
        /// `setup` (the one write of identify, subscribe, agents and the first list page),
        /// `list-workspaces`, or the read's own name.
        public var cmd: String
        public var sentMs: Double
        /// The reply's first bytes on the channel (nil when it came in the same read as its end).
        public var firstByteMs: Double?
        public var lastByteMs: Double
        /// Bytes the reply took on the channel: compressed when it was.
        public var wireBytes: Int
        /// Bytes of the reply's text, after inflate.
        public var bytes: Int
        /// Rows the reply held, when it is a list page that said.
        public var rows: Int?

        public init(cmd: String, sentMs: Double, firstByteMs: Double? = nil, lastByteMs: Double,
                    wireBytes: Int, bytes: Int, rows: Int? = nil) {
            self.cmd = cmd
            self.sentMs = sentMs
            self.firstByteMs = firstByteMs
            self.lastByteMs = lastByteMs
            self.wireBytes = wireBytes
            self.bytes = bytes
            self.rows = rows
        }

        /// From the request to its first byte: the round trip plus the Mac's serve time.
        public var waitMs: Double { (firstByteMs ?? lastByteMs) - sentMs }
        /// From its first byte to its last: the transfer.
        public var transferMs: Double { lastByteMs - (firstByteMs ?? lastByteMs) }
        public var totalMs: Double { lastByteMs - sentMs }
    }

    /// One step of the dial, as the link measured it (`wg_handshake`, `turn_allocate`, ...).
    public struct DialStep: Sendable, Codable, Equatable {
        public var name: String
        public var ms: Double
        public init(name: String, ms: Double) {
            self.name = name
            self.ms = ms
        }
    }

    public var id: UUID
    /// The phone's opaque id for the Mac.
    public var macID: String
    public var kind: Kind
    /// `launch` or `foreground`: what the origin of the times is.
    public var attempt: String
    /// Wall time the load began, for the dashboard's list only.
    public var startedAt: Date
    /// ``LatencyRecorder/Network`` raw value: `wifi`, `cellular`, `other`, `none`.
    public var network: String?
    /// ``LatencyRecorder/Path`` raw value: `direct`, `lan`, `turn`, `turn_tls`, `relay`, ...
    public var path: String?
    /// `wireguard`, `webrtc`, `tailscale`.
    public var transport: String?

    public var linkUpMs: Double?
    public var dialSteps: [DialStep] = []
    public var channelOpenMs: Double?
    public var requests: [Request] = []
    /// The first rows on screen (the first page's), while the rest are read.
    public var firstRowsMs: Double?
    public var applyStartMs: Double?
    public var applyEndMs: Double?
    /// The list went live (the whole tree applied).
    public var liveMs: Double?
    /// The top "Updating…" went away (nil when it never showed or this load did not clear it).
    public var updatingClearedMs: Double?
    public var capabilities: [Capability] = []
    public var rows: Int?
    public var outcome: Outcome = .inProgress
    /// Why it was not complete, one short word.
    public var reason: String?

    public init(id: UUID = UUID(), macID: String, kind: Kind, attempt: String, startedAt: Date = Date()) {
        self.id = id
        self.macID = macID
        self.kind = kind
        self.attempt = attempt
        self.startedAt = startedAt
    }

    // MARK: Derived

    /// The list pages, the setup's first page included.
    public var listRequests: [Request] { requests.filter { $0.cmd == "setup" || $0.cmd == "list-workspaces" } }
    public var pageCount: Int { listRequests.count }
    public var wireBytes: Int { requests.reduce(0) { $0 + $1.wireBytes } }
    public var bytes: Int { requests.reduce(0) { $0 + $1.bytes } }
    /// The WireGuard handshake as the dial measured it.
    public var handshakeMs: Double? { Self.handshakeMs(dialSteps.map { ($0.name, $0.ms) }) }

    /// The WireGuard handshake's duration from a dial's marks, which are cumulative from the dial's
    /// start (Rust `timing.rs`): `wg_resp_received` less `wg_init_sent`, or a step already named for
    /// the handshake. Nil when neither is there (a WebRTC or Tailscale dial) or they are out of order.
    public static func handshakeMs(_ steps: [(String, Double)]) -> Double? {
        if let named = steps.first(where: { $0.0.contains("handshake") }) { return named.1 }
        guard let sent = steps.first(where: { $0.0 == "wg_init_sent" })?.1,
              let received = steps.first(where: { $0.0 == "wg_resp_received" })?.1,
              received >= sent else { return nil }
        return received - sent
    }
    /// Time list pages spent waiting for their first byte, summed over the pages. Pages of one
    /// window are read at once (`WorkspaceSync.listWindow`), so the sum can be longer than the
    /// "pages" phase: that phase is the wall time.
    public var pageWaitMs: Double { listRequests.reduce(0) { $0 + $1.waitMs } }
    public var pageTransferMs: Double { listRequests.reduce(0) { $0 + $1.transferMs } }
    /// The end of the load: "Updating…" cleared, else the list live, else the last step seen.
    public var endMs: Double? {
        updatingClearedMs ?? liveMs ?? applyEndMs ?? requests.map(\.lastByteMs).max() ?? channelOpenMs
    }

    /// One bar of the waterfall.
    public struct Phase: Sendable, Equatable, Codable {
        public var name: String
        public var startMs: Double
        public var endMs: Double
        public var ms: Double { max(0, endMs - startMs) }
    }

    /// The load's phases in order, each from where the one before it ended. A phase with no
    /// mark is left out, and the next one starts where the last known one ended.
    public var phases: [Phase] {
        var out: [Phase] = []
        var at = 0.0
        func add(_ name: String, _ end: Double?) {
            guard let end, end >= at else { return }
            out.append(Phase(name: name, startMs: at, endMs: end))
            at = end
        }
        add("connect", linkUpMs)
        add("channel", channelOpenMs)
        let list = listRequests
        if let setup = list.first(where: { $0.cmd == "setup" }) { add("setup", setup.lastByteMs) }
        add("pages", list.filter { $0.cmd == "list-workspaces" }.map(\.lastByteMs).max())
        add("apply", applyEndMs ?? liveMs)
        // The order and pins (`list-personal`, `sidebar_layout.get`, `sidebar.get`) read after the
        // list went live: "Updating…" waits for them too.
        add("reads", requests.filter { $0.cmd != "setup" && $0.cmd != "list-workspaces" }.map(\.lastByteMs).max())
        add("updating", updatingClearedMs)
        return out
    }

    public var totalMs: Double? { endMs }
    public var biggestPhase: Phase? { phases.max { $0.ms < $1.ms } }
}

/// Where loads are recorded: the link, the daemon channel, the list's pages and the list's
/// "Updating…" all report here by Mac id, from any thread (one lock, no allocation on the
/// hot path beyond the request record). Finished loads stay for the dashboard, at most
/// ``historyPerMac`` a Mac, and go to every observer (telemetry).
public final class WorkspaceListLoadRecorder: @unchecked Sendable {
    public static let shared = WorkspaceListLoadRecorder()
    public static let historyPerMac = 12
    /// A link that came up this long before its list began is not this load's connect.
    static let linkFreshness: Duration = .seconds(120)

    private struct LinkFacts {
        var at: ContinuousClock.Instant
        var path: String?
        var transport: String?
        var dialSteps: [WorkspaceListLoad.DialStep]
    }

    private struct Active {
        var load: WorkspaceListLoad
        /// The instant whose offset from the origin is `originOffsetMs`.
        var anchor: ContinuousClock.Instant
        var anchorMs: Double
    }

    private let lock = NSLock()
    private var links: [String: LinkFacts] = [:]
    private var active: [String: Active] = [:]
    private var history: [String: [WorkspaceListLoad]] = [:]
    private var seenMacs: Set<String> = []
    private var observers: [@Sendable (WorkspaceListLoad) -> Void] = []
    private let elapsed: @Sendable () -> (attempt: String, ms: Double)
    private let network: @Sendable () -> String?
    /// The instant `elapsed` is read at, and the one a call without `at:` happened at. One clock for
    /// both: a test that gives `elapsed` its own time gives this the same time, so no millisecond
    /// the test spends running moves a measured phase.
    private let clock: @Sendable () -> ContinuousClock.Instant

    public init(elapsed: (@Sendable () -> (attempt: String, ms: Double))? = nil,
                network: (@Sendable () -> String?)? = nil,
                now: (@Sendable () -> ContinuousClock.Instant)? = nil) {
        self.elapsed = elapsed ?? { (ConnectTimeline.shared.attemptName, ConnectTimeline.shared.elapsedMillis) }
        self.network = network ?? { LatencyRecorder.shared.network?.rawValue }
        clock = now ?? { .now }
    }

    /// Calls `observer` with each load when it ends, and again when "Updating…" clears after it
    /// ended (same `id`: keep the last).
    public func addObserver(_ observer: @escaping @Sendable (WorkspaceListLoad) -> Void) {
        lock.withLock { observers.append(observer) }
    }

    /// The link to `macID` came up: its path, transport and dial steps, for the next load.
    public func noteLink(macID: String, path: String?, transport: String?, dialSteps: [(String, Double)] = [],
                         at: ContinuousClock.Instant? = nil) {
        let at = at ?? clock()
        let steps = dialSteps.map { WorkspaceListLoad.DialStep(name: $0.0, ms: $0.1) }
        lock.withLock {
            var facts = links[macID] ?? LinkFacts(at: at, path: path, transport: transport, dialSteps: [])
            facts.at = at
            facts.path = path ?? facts.path
            facts.transport = transport ?? facts.transport
            if !steps.isEmpty { facts.dialSteps = steps }
            links[macID] = facts
            if var current = active[macID], current.load.path == nil {
                current.load.path = facts.path
                current.load.transport = facts.transport
                active[macID] = current
            }
        }
    }

    /// A daemon channel to `macID` opened and its list is about to be read: a new load. A load of
    /// the same Mac still running ends as `partial` (a newer one took over).
    @discardableResult
    public func begin(macID: String, kind explicitKind: WorkspaceListLoad.Kind? = nil,
                      at instant: ContinuousClock.Instant? = nil) -> UUID {
        let current = clock()
        let now = instant ?? current
        let (attempt, sinceNow) = elapsed()
        // `now` may be a moment ago (the setup batch's write): the origin offset is taken back by as much.
        let sinceOrigin = max(0, sinceNow - Self.ms(current - now))
        var ended: WorkspaceListLoad?
        let load: WorkspaceListLoad = lock.withLock {
            if var old = active.removeValue(forKey: macID) {
                old.load.outcome = .partial
                old.load.reason = old.load.reason ?? "superseded"
                ended = old.load
                keep(old.load)
            }
            let kind = explicitKind ?? (seenMacs.insert(macID).inserted ? .cold : .reconnect)
            var load = WorkspaceListLoad(macID: macID, kind: kind, attempt: attempt)
            load.network = network()
            load.channelOpenMs = sinceOrigin
            if let link = links[macID] {
                load.path = link.path
                load.transport = link.transport
                if now - link.at <= Self.linkFreshness {
                    load.linkUpMs = max(0, sinceOrigin - Self.ms(now - link.at))
                    load.dialSteps = link.dialSteps
                }
            }
            active[macID] = Active(load: load, anchor: now, anchorMs: sinceOrigin)
            return load
        }
        if let ended { notify(ended) }
        return load.id
    }

    /// Milliseconds since the origin of `macID`'s running load for `instant`.
    private func offset(_ active: Active, _ instant: ContinuousClock.Instant) -> Double {
        active.anchorMs + Self.ms(instant - active.anchor)
    }

    /// One request's reply arrived (or the setup batch's).
    public func request(macID: String, cmd: String, sent: ContinuousClock.Instant, firstByte: ContinuousClock.Instant?,
                        lastByte: ContinuousClock.Instant? = nil, wireBytes: Int, bytes: Int, rows: Int? = nil) {
        let lastByte = lastByte ?? clock()
        lock.withLock {
            guard var current = active[macID] else { return }
            current.load.requests.append(.init(
                cmd: cmd, sentMs: offset(current, sent), firstByteMs: firstByte.map { offset(current, $0) },
                lastByteMs: offset(current, lastByte), wireBytes: wireBytes, bytes: bytes, rows: rows))
            active[macID] = current
        }
    }

    public func capabilities(macID: String, _ words: some Sequence<String>) {
        let known = words.compactMap(WorkspaceListLoad.Capability.init(rawValue:))
        lock.withLock {
            guard var current = active[macID] else { return }
            let all = Set(current.load.capabilities).union(known)
            current.load.capabilities = WorkspaceListLoad.Capability.allCases.filter(all.contains)
            active[macID] = current
        }
    }

    public enum Mark: Sendable { case firstRows, applyStart, applyEnd, live }

    public func mark(macID: String, _ mark: Mark, at: ContinuousClock.Instant? = nil) {
        let at = at ?? clock()
        lock.withLock {
            guard var current = active[macID] else { return }
            let ms = offset(current, at)
            switch mark {
            case .firstRows: if current.load.firstRowsMs == nil { current.load.firstRowsMs = ms }
            case .applyStart: current.load.applyStartMs = ms
            case .applyEnd: current.load.applyEndMs = ms
            case .live: current.load.liveMs = ms
            }
            active[macID] = current
        }
    }

    /// The load ended: the list is live (`complete`), or it never will be.
    public func finish(macID: String, outcome: WorkspaceListLoad.Outcome, rows: Int? = nil, reason: String? = nil,
                       at: ContinuousClock.Instant? = nil) {
        let at = at ?? clock()
        let done: WorkspaceListLoad? = lock.withLock {
            guard var current = active.removeValue(forKey: macID) else { return nil }
            if outcome == .complete, current.load.liveMs == nil { current.load.liveMs = offset(current, at) }
            // A reply smaller on the channel than its text came deflated.
            if current.load.requests.contains(where: { $0.wireBytes < $0.bytes }),
               !current.load.capabilities.contains(.deflate) {
                current.load.capabilities = WorkspaceListLoad.Capability.allCases.filter {
                    $0 == .deflate || current.load.capabilities.contains($0)
                }
            }
            current.load.outcome = outcome
            current.load.rows = rows ?? current.load.rows
            current.load.reason = reason
            keep(current.load)
            return current.load
        }
        if let done { notify(done) }
    }

    /// The top "Updating…" went away: the latest load of each Mac that ended within the last
    /// minute and has not had it yet gets this time.
    public func updatingCleared(at now: ContinuousClock.Instant = .now) {
        let sinceOrigin = elapsed().ms
        let amended: [WorkspaceListLoad] = lock.withLock {
            var out: [WorkspaceListLoad] = []
            for (mac, loads) in history {
                guard var last = loads.last, last.updatingClearedMs == nil, let live = last.liveMs,
                      sinceOrigin >= live, sinceOrigin - live < 60_000 else { continue }
                last.updatingClearedMs = sinceOrigin
                history[mac]?[loads.count - 1] = last
                out.append(last)
            }
            return out
        }
        amended.forEach(notify)
    }

    /// The finished loads of every Mac, newest last.
    public func loads() -> [WorkspaceListLoad] {
        lock.withLock { history.values.flatMap { $0 }.sorted { $0.startedAt < $1.startedAt } }
    }

    /// The newest finished cold load of any Mac.
    public func lastCold() -> WorkspaceListLoad? {
        loads().last { $0.kind == .cold }
    }

    public func reset() {
        lock.withLock {
            links = [:]
            active = [:]
            history = [:]
            seenMacs = []
        }
    }

    private func keep(_ load: WorkspaceListLoad) {
        var loads = history[load.macID] ?? []
        loads.append(load)
        if loads.count > Self.historyPerMac { loads.removeFirst(loads.count - Self.historyPerMac) }
        history[load.macID] = loads
    }

    private func notify(_ load: WorkspaceListLoad) {
        for observer in lock.withLock({ observers }) { observer(load) }
    }

    static func ms(_ duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        return Double(seconds) * 1000 + Double(attoseconds) / 1e15
    }
}
