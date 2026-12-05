import CmuxTelemetryUplink
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "timing")

/// Time to a usable Mac, step by step: each step is logged once per
/// attempt as `timing <attempt> <step> +<ms since the attempt> (<ms since
/// process start>)` under the `timing` category. An attempt starts at
/// launch, and again at each foreground (`begin`). verify/fast-connect.md
/// reads these lines.
public final class ConnectTimeline: @unchecked Sendable {
    public static let shared = ConnectTimeline()

    private let lock = NSLock()
    private let processStart: Date
    private var attemptStart: Date
    private var attempt = "launch"
    private var seen: Set<String> = []

    init() {
        processStart = Self.processStartDate() ?? Date()
        attemptStart = processStart
    }

    /// A new attempt (say `foreground`) measured from now.
    public func begin(_ name: String) {
        lock.withLock {
            attempt = name
            attemptStart = Date()
            seen = []
        }
        log.info("timing \(name, privacy: .public) begin (\(Self.ms(Date().timeIntervalSince(self.processStart)), privacy: .public) since process start)")
    }

    /// Records `step` once per attempt.
    public func mark(_ step: String, detail: String = "") {
        let now = Date()
        let (attempt, since, first) = lock.withLock { () -> (String, TimeInterval, Bool) in
            (self.attempt, now.timeIntervalSince(attemptStart), seen.insert(step).inserted)
        }
        guard first else { return }
        let total = now.timeIntervalSince(processStart)
        log.info("timing \(attempt, privacy: .public) \(step, privacy: .public) +\(Self.ms(since), privacy: .public) (\(Self.ms(total), privacy: .public)) \(detail, privacy: .public)")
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
        let (population, facts) = lock.withLock { () -> (LatencyRecorder.Population?, LaunchFacts) in
            guard !attemptDone else { return (nil, facts) }
            attemptDone = true
            return (population(), facts)
        }
        guard let population else { return }
        submit(launchRecord(population: population, ttuMs: nil, facts: facts))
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

    /// Milliseconds since the current attempt began.
    public var elapsedMillis: Double {
        lock.withLock { Date().timeIntervalSince(attemptStart) * 1000 }
    }

    static func ms(_ seconds: TimeInterval) -> String {
        String(format: "%.0fms", seconds * 1000)
    }

    private static func processStartDate() -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }
}
