import CmuxNextCompat
import CmuxNextSettings
import CmuxNextSignposts
import Foundation

/// `perf.record`: one opt-in recording window of where the main thread's time went, named by the app
/// itself, for `cmux app perf doctor --record 60s`.
///
/// Leo, 2026-11-30: "we should be able to keep having opt in logs and whatever and have good tools (hell
/// even have cmux doctor or some stuff) output useful logs and timing measurements and be able to see
/// where our frames and cpu/ram go". Finding the sidebar lag took an agent running `sample` on his app and
/// a dSYM from a nightly run's artifacts; this reply names the sidebar rows pass's share directly.
///
/// `{"action": "start"}` clears and starts ``SignpostTally`` and marks the watchdog's newest stall;
/// `{"action": "stop"}` ends the window and answers the report; no action reads the window so far.
/// The report has:
/// - `spans`: each signpost name's count, total, maximum and share of the window (`share_pct`), the
///   largest first. Shares nest: `stall.main_task` contains the passes it ran (`stall.sidebar_rows`),
///   so they do not add up to 100.
/// - `stalls`: main-thread stalls of at least 100 ms the watchdog caught in the window, slowest first,
///   each with its stack symbolicated in-process (``StackSymbolicator``: the app's own symbol map in
///   Release, `dladdr` elsewhere), so no dSYM step.
///
/// Gated by ``PerfProbes``: refused while the probes are off, and turning them off stops a recording.
/// Off, the cost is ``SignpostTally``'s one relaxed load per interval begin. Nothing is written or sent
/// anywhere: the reply goes to the caller only.
public final class PerfRecord: Sendable {
    nonisolated public static let method = "perf.record"
    /// The shortest stall a report lists with its stack.
    nonisolated static let stallFloor = Duration.milliseconds(100)
    /// At most this many stalls (the slowest) and frames per stall in one reply.
    nonisolated static let maxStalls = 20
    nonisolated static let maxFrames = 32

    private let tally: SignpostTally
    private let log: HangLog
    /// The watchdog's newest record when the window started and, once stopped, when it stopped; nil before any start.
    private let marks = Mutex<(start: UInt64, end: UInt64?)?>(nil)
    /// Settings > Privacy and Security > Performance Detail is on (``PerfProbes/setStanding(_:)``): a window is always
    /// open, and a `stop` (a `--record` run's end) opens the next one at once.
    private let standing = Atomic<Bool>(false)

    init(tally: SignpostTally = .shared, log: HangLog) {
        self.tally = tally
        self.log = log
    }

    /// Answers one `perf.record` request (the gate already checked).
    func handle(_ params: [String: JSONValue]) throws -> JSONValue {
        switch params["action"]?.stringValue {
        case "start":
            open()
            return report(tally.snapshot())
        case "stop":
            let snapshot = tally.stop()
            closeWindow()
            let answer = report(snapshot)
            if standing.load(ordering: .relaxed) { open() }
            return answer
        case nil, "read":
            return report(tally.snapshot())
        case let other?:
            throw ControlError.invalidParams("action must be start, stop or read, not \(other)")
        }
    }

    /// Clears the sums and opens a window from now.
    private func open() {
        let mark = log.lastSequence
        marks.withLock { $0 = (start: mark, end: nil) }
        tally.start()
    }

    /// On: a window opens now unless one is open, and stays open until off. Off: the window ends.
    func setStanding(_ on: Bool) {
        standing.store(on, ordering: .relaxed)
        if on { if !tally.isOn { open() } } else { stop() }
    }

    var isStanding: Bool { standing.load(ordering: .relaxed) }

    /// Ends a recording (the probes went off).
    func stop() {
        if tally.isOn { tally.stop() }
        closeWindow()
    }

    /// Stalls the watchdog records after a stop are not the window's.
    private func closeWindow() {
        let mark = log.lastSequence
        marks.withLock { if let open = $0, open.end == nil { $0 = (start: open.start, end: mark) } }
    }

    func report(_ snapshot: SignpostTally.Snapshot) -> JSONValue {
        let window = Double(snapshot.windowNanos)
        let spans: [JSONValue] = snapshot.entries.map { key, entry in
            let parts = key.split(separator: " ", maxSplits: 1).map(String.init)
            var object: [String: JSONValue] = [
                "name": .string(parts[0]),
                "count": JSONValue(Int(clamping: entry.count)),
                "total_ms": .number(Self.milliseconds(entry.totalNanos)),
                "max_ms": .number(Self.milliseconds(entry.maxNanos)),
                "share_pct": .number(window > 0 ? Self.rounded(Double(entry.totalNanos) / window * 100) : 0),
            ]
            if parts.count > 1 { object["detail"] = .string(parts[1]) }
            return .object(object)
        }
        let marked = marks.withLock { $0 }
        let stalls = marked.map { marked in log.records(after: marked.start).filter { $0.sequence <= marked.end ?? .max } } ?? []
        let listed = stalls.filter { $0.kind == .stall && $0.duration >= Self.stallFloor }
            .sorted { $0.duration > $1.duration }
        return [
            "recording": .bool(snapshot.recording),
            "window_ms": .number(Self.milliseconds(snapshot.windowNanos)),
            "spans": .array(spans),
            "stalls_over_100ms": JSONValue(listed.count),
            "stalls": .array(listed.prefix(Self.maxStalls).map(Self.stallJSON)),
        ]
    }

    /// One stall with its symbolicated stack, top frame first. Symbolicates; call off the main thread.
    static func stallJSON(_ record: HangRecord) -> JSONValue {
        let frames = StackSymbolicator().frames(for: Array(record.addresses.prefix(maxFrames)))
        var object: [String: JSONValue] = [
            "duration_ms": .number(rounded(record.duration.fractionalMilliseconds)),
            "cpu_ms": .number(rounded(record.cpu.fractionalMilliseconds)),
            "start_uptime_ns": .number(Double(record.startUptimeNanos)),
            "frames": .array(frames.map { .string($0.description) }),
        ]
        // The task it caught, the checked blocking call, the verdict (our code or the Mac) and the cause.
        object.merge(record.details) { current, _ in current }
        return .object(object)
    }

    static func milliseconds(_ nanos: UInt64) -> Double { rounded(Double(nanos) / 1e6) }

    static func rounded(_ value: Double) -> Double { (value * 100).rounded() / 100 }
}
