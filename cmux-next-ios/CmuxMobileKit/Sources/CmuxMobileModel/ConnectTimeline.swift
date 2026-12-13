import CmuxTelemetryUplink
import Foundation
#if canImport(OSLog)
import OSLog
#endif

private let log = Logger(subsystem: "dev.cmux.mobile", category: "timing")

/// Time to a usable Mac, step by step: each step is logged once per
/// attempt as `timing <attempt> <step> +<ms since the attempt> (<ms since
/// process start>)` under the `timing` category. An attempt starts at
/// launch, and again at each foreground (`begin`). verify/fast-connect.md
/// reads these lines.
///
/// The same steps feed observability (docs/OBSERVABILITY.md): the time from the attempt's start to
/// `cached_rows`, `link_connected` and `usable` goes to ``LatencyRecorder`` as surface `ttu`, and
/// each attempt sends one `launch` record when it reaches usable, or when it ends without
/// (the next attempt begins, or the app leaves the front). An attempt that is interrupted by the
/// app leaving the front sends nothing more: a duration that spans a suspension is not time to
/// usable. Cold and warm are launches without and with the saved workspace list
/// (`snapshot_restored`); `foreground` is a return to the front of a running process.
public final class ConnectTimeline: @unchecked Sendable {
    public static let shared = ConnectTimeline()

    /// What a `launch` record says about the phone beyond the timing. Set by the coordinator and
    /// the links as they learn it; read when the record is made.
    public struct LaunchFacts: Sendable, Equatable {
        public var signedIn = false
        public var pairedMacs: Int?
        public var transport: LatencyRecorder.Transport?
        public var path: LatencyRecorder.Path?

        public init() {}
    }

    private let lock = NSLock()
    private let processStart: Date
    private var attemptStart: Date
    private var attempt = "launch"
    private var seen: Set<String> = []

    // Observability.
    private let clock: ForegroundClock
    private let recorder: LatencyRecorder
    private let submit: @Sendable (TelemetryRecord) -> Void
    /// The session timeline's gate (``SessionTimeline/isOn``): the steps only the team sends.
    private let team: @Sendable () -> Bool
    private var attemptTick: TimeInterval
    /// This attempt's telemetry is over (usable reached, or the attempt ended).
    private var attemptDone = false
    private var facts = LaunchFacts()

    init(processStart: Date? = nil, clock: ForegroundClock = .shared, recorder: LatencyRecorder = .shared,
         submit: @escaping @Sendable (TelemetryRecord) -> Void = { TelemetryUplink.shared.submit($0) },
         team: @escaping @Sendable () -> Bool = { SessionTimeline.shared.isOn }) {
        let start = processStart ?? Self.processStartDate() ?? Date()
        self.processStart = start
        attemptStart = start
        self.clock = clock
        self.recorder = recorder
        self.submit = submit
        self.team = team
        attemptTick = clock.now() - max(0, Date().timeIntervalSince(start))
        clock.addObserver { [weak self] foreground in
            if !foreground { self?.endAttempt() }
        }
    }

    /// Starts following whether the app is in front and which network the phone is on, for the
    /// latency, launch and usage records: a duration across a suspension is not time anyone waited.
    /// Called once, from the app's `init`; a launch with no account needs it too.
    @MainActor
    public static func followApplicationState() {
        _ = shared
        TelemetryLifecycle.start()
        // Each Workspaces list load (WorkspaceListLoad) as a `workspace_list_fetch` record and `ttu` samples.
        WorkspaceListLoadTelemetry.shared.start()
    }

    /// What the next `launch` record will say about the phone.
    public func updateLaunchFacts(_ update: (inout LaunchFacts) -> Void) {
        lock.withLock { update(&facts) }
    }

    /// A new attempt (say `foreground`) measured from now.
    public func begin(_ name: String) {
        // The attempt starts in front: tell the clock first, so its samples are not judged against
        // an earlier foreground stretch when UIKit's notification is a moment behind.
        if name == "foreground" { clock.enterForeground() }
        endAttempt()
        lock.withLock {
            attempt = name
            attemptStart = Date()
            attemptTick = clock.now()
            attemptDone = false
            seen = []
        }
        log.info("timing \(name, privacy: .public) begin (\(Self.ms(Date().timeIntervalSince(self.processStart)), privacy: .public) since process start)")
    }

    /// Records `step` once per attempt.
    public func mark(_ step: String, detail: String = "") {
        let now = Date()
        let tick = clock.now()
        let (attempt, since, first, plan) = lock.withLock { () -> (String, TimeInterval, Bool, Plan?) in
            let first = seen.insert(step).inserted
            return (self.attempt, now.timeIntervalSince(attemptStart), first, first ? self.plan(for: step, tick: tick) : nil)
        }
        guard first else { return }
        let total = now.timeIntervalSince(processStart)
        log.info("timing \(attempt, privacy: .public) \(step, privacy: .public) +\(Self.ms(since), privacy: .public) (\(Self.ms(total), privacy: .public)) \(detail, privacy: .public)")
        if let plan { send(plan) }
    }

    // MARK: Observability

    /// What a step sends once it is known to belong to the running attempt (made under the lock).
    private struct Plan {
        var op: String
        var ms: Double
        var population: LatencyRecorder.Population
        var usable: Bool
        var facts: LaunchFacts
    }

    /// The step's `ttu` op, and whether reaching it means the person can use the app: the first
    /// live row on screen at launch; on a return to the front also the live tree, or the link
    /// answering (a link that stayed up has no new rows to show).
    private func plan(for step: String, tick: TimeInterval) -> Plan? {
        guard !attemptDone else { return nil }
        let op: String
        var usable = false
        switch step {
        case "workspace_row_cached": op = "cached_rows"
        case "link_connected": op = "link_connected"
        // The Mac's daemon channel opened on the link, and its setup (the list's first page) answered.
        // Team only (the session timeline's gate): everyone else sends the steps they sent before.
        case "daemon_channel_open":
            guard team() else { return nil }
            op = "daemon_channel_open"
        case "first_daemon_response":
            guard team() else { return nil }
            op = "first_daemon_response"
        case "workspace_row_live":
            op = "usable"
            usable = true
        case "workspaces_live", "link_alive", "link_standby_promoted":
            guard attempt == "foreground" else { return nil }
            op = "usable"
            usable = true
        default: return nil
        }
        if usable { attemptDone = true }
        return Plan(op: op, ms: max(0, (tick - attemptTick) * 1000), population: population(), usable: usable, facts: facts)
    }

    private func population() -> LatencyRecorder.Population {
        if attempt == "foreground" { return .foreground }
        return seen.contains("snapshot_restored") ? .warm : .cold
    }

    private func send(_ plan: Plan) {
        recorder.record(surface: .ttu, op: plan.op, ms: plan.ms, outcome: .ok,
                        context: .init(transport: plan.facts.transport, path: plan.facts.path, population: plan.population))
        guard plan.usable else { return }
        // A time that spans a suspension is not a time to usable (the recorder dropped its sample too).
        guard clock.scope(forDurationMs: plan.ms) == .foreground else { return }
        submit(launchRecord(population: plan.population, ttuMs: plan.ms, facts: plan.facts))
    }

    /// The attempt ends without having reached usable (the next attempt begins, or the app leaves
    /// the front): one `launch` record that says so.
    private func endAttempt() {
        // Not named `population` / `facts`: a local of that name hides the method and the property inside its own initializer.
        let (endedPopulation, endedFacts) = lock.withLock { () -> (LatencyRecorder.Population?, LaunchFacts) in
            guard !attemptDone else { return (nil, self.facts) }
            attemptDone = true
            return (self.population(), self.facts)
        }
        guard let endedPopulation else { return }
        submit(launchRecord(population: endedPopulation, ttuMs: nil, facts: endedFacts))
    }

    private func launchRecord(population: LatencyRecorder.Population, ttuMs: Double?, facts: LaunchFacts) -> TelemetryRecord {
        var fields: [String: TelemetryRecord.Field] = [
            "population": .code(population.rawValue),
            "reached_usable": .flag(ttuMs != nil),
            "signed_in": .flag(facts.signedIn),
        ]
        if let ttuMs { fields["ttu_ms"] = .number(min(600_000, ttuMs.rounded())) }
        if let macs = facts.pairedMacs { fields["paired_macs"] = .number(Double(min(100, macs))) }
        if let transport = facts.transport { fields["transport"] = .code(transport.rawValue) }
        if let path = facts.path { fields["path"] = .code(path.rawValue) }
        if let network = recorder.network { fields["network"] = .code(network.rawValue) }
        return TelemetryRecord(kind: .launch, fields: fields)
    }

    /// Records a UI event every time it happens (not once per attempt), for
    /// latencies the E2E rig maps onto its screen recording: `timing event
    /// <step> (<ms since process start>) <detail>`. The log line's own
    /// timestamp is the event time.
    public func event(_ step: String, detail: String = "") {
        let total = Date().timeIntervalSince(processStart)
        log.info("timing event \(step, privacy: .public) (\(Self.ms(total), privacy: .public)) \(detail, privacy: .public)")
    }

    /// Seconds since the process started.
    public var sinceProcessStart: TimeInterval { Date().timeIntervalSince(processStart) }

    /// The current attempt's name: `launch`, or `foreground` after a return to the front.
    public var attemptName: String { lock.withLock { attempt } }

    /// Milliseconds since the current attempt began.
    public var elapsedMillis: Double {
        lock.withLock { Date().timeIntervalSince(attemptStart) * 1000 }
    }

    static func ms(_ seconds: TimeInterval) -> String {
        String(format: "%.0fms", seconds * 1000)
    }

    private static func processStartDate() -> Date? {
        #if canImport(Darwin)
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
        #else
        return nil
        #endif
    }
}
