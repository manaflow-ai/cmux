public import Foundation

/// A journal of the external pump's firings (`debug.cef` `pump_firings`; debug and bench builds): how long each
/// `CefDoMessageLoopWork` call held the main thread, how much of that was the thread's own CPU time, and what cmux
/// did to its pages just before.
///
/// Why it exists: one firing is one call into Chromium on the app's main thread, and a Chromium task that waits
/// on another process holds the app for as long (2026-12-07, 1,500 workspaces under load: one firing took 297 ms of
/// wall time and 13.6 ms of CPU; the task destroyed a hidden page's compositor, which waits for the GPU process).
/// The stall journal names such a firing only when it passes 50 ms and only down to cmux's frames. This counts every
/// firing by length, keeps the long ones with the page events of the 100 ms before them, and adds the long ones up
/// by those events, so a run says which of cmux's own steps the waits follow.
///
/// Pure value logic: the pump gives the times (its clock's seconds, `CLOCK_UPTIME_RAW`, the clock of `debug.hangs`).
public nonisolated struct CEFPumpFirings: Equatable, Sendable {
    /// A step of a page's content lifecycle (``BrowserLifecycleTrace``), kept until the firings after it are judged.
    public struct Note: Equatable, Sendable {
        public var at: TimeInterval
        public var tab: String
        public var event: String
    }

    /// One firing of ``longFrom`` or more.
    public struct Firing: Equatable, Sendable {
        public var start: TimeInterval
        public var wall: TimeInterval
        public var cpu: TimeInterval
        /// The page events from ``window`` before the firing began until it ended, oldest first.
        public var before: [Note]
    }

    /// Firings up to one length (`under`; nil for the last, open one), added up.
    public struct Bucket: Equatable, Sendable {
        public var under: TimeInterval?
        public var count = 0
        public var wall: TimeInterval = 0
        public var cpu: TimeInterval = 0
    }

    /// The long firings that followed one set of page events (``causeName(of:)``), added up.
    public struct Cause: Equatable, Sendable {
        public var count = 0
        public var wall: TimeInterval = 0
        public var cpu: TimeInterval = 0
        public var longest: TimeInterval = 0
    }

    /// From here a firing is long: half a 60 Hz refresh. A longer one alone costs the frame it lands in.
    public static let longFrom: TimeInterval = 0.008
    /// A long firing waited when its CPU time is under half of its wall time: the thread slept in it.
    public static let waitedShare = 0.5
    /// How far back a firing's page events are read.
    public static let window: TimeInterval = 0.1
    static let bounds: [TimeInterval] = [0.001, 0.004, 0.008, 0.016, 0.05, 0.1]
    static let longKept = 128
    static let notesKept = 64

    public private(set) var buckets: [Bucket] = bounds.map { Bucket(under: $0) } + [Bucket(under: nil)]
    /// The last ``longKept`` long firings, oldest first.
    public private(set) var long: [Firing] = []
    /// Long firings since the start, by the page events before them (`none` when there were none).
    public private(set) var causes: [String: Cause] = [:]
    /// Long firings that waited (``waitedShare``), and the time they slept: wall less CPU.
    public private(set) var waited = 0
    public private(set) var waitedSeconds: TimeInterval = 0
    private var notes: [Note] = []

    public init() {}

    /// A page lifecycle step at `now`. Only the steps that change what Chromium shows or owns are kept.
    public mutating func note(tab: String, event: String, now: TimeInterval) {
        guard Self.kind(of: event) != nil else { return }
        if notes.count == Self.notesKept { notes.removeFirst() }
        notes.append(Note(at: now, tab: tab, event: event))
    }

    /// One `CefDoMessageLoopWork` call that began at `start`, took `wall` seconds and `cpu` of the thread's time.
    public mutating func record(start: TimeInterval, wall: TimeInterval, cpu: TimeInterval) {
        let index = Self.bounds.firstIndex { wall < $0 } ?? Self.bounds.count
        buckets[index].count += 1
        buckets[index].wall += wall
        buckets[index].cpu += cpu
        guard wall >= Self.longFrom else { return }
        let before = notes.filter { $0.at >= start - Self.window && $0.at <= start + wall }
        if long.count == Self.longKept { long.removeFirst() }
        long.append(Firing(start: start, wall: wall, cpu: cpu, before: before))
        var cause = causes[Self.causeName(of: before), default: Cause()]
        cause.count += 1
        cause.wall += wall
        cause.cpu += cpu
        cause.longest = max(cause.longest, wall)
        causes[Self.causeName(of: before)] = cause
        if cpu < wall * Self.waitedShare {
            waited += 1
            waitedSeconds += wall - cpu
        }
    }

    /// What a lifecycle event did to a page, nil for the events that change nothing Chromium shows or owns:
    /// `hide` and `show` (the content lifecycle's `visible(_)` when it changed the page; `resync` when the page was
    /// already so: a parked view takes its visibility again), `present` and `conceal` (a pane host takes or drops the
    /// tab), `created` (the browser attached) and `closed`.
    static func kind(of event: String) -> String? {
        if event.hasPrefix("visible(false) was=true") { return "hide" }
        if event.hasPrefix("visible(true) was=false") { return "show" }
        if event.hasPrefix("visible(") { return "resync" }
        if event.hasPrefix("host-present") { return "present" }
        if event.hasPrefix("host-conceal") { return "conceal" }
        if event.hasPrefix("attach") { return "created" }
        if event.hasPrefix("chromium-before-close") { return "closed" }
        return nil
    }

    /// The kinds of `notes`, each once, sorted and joined with `+`; `none` when empty.
    static func causeName(of notes: [Note]) -> String {
        let kinds = Set(notes.compactMap { kind(of: $0.event) })
        return kinds.isEmpty ? "none" : kinds.sorted().joined(separator: "+")
    }

    /// `debug.cef` `pump_firings`: plain JSON values, times in milliseconds, `start_uptime_ns` on the clock of
    /// `debug.hangs`. `ms_before` of a page event is negative when it happened inside the firing.
    public var report: [String: Any] {
        func ms(_ seconds: TimeInterval) -> Double { (seconds * 1_000_000).rounded() / 1_000 }
        let bucketRows: [[String: Any]] = buckets.map {
            ["under_ms": $0.under.map { ms($0) as Any } ?? NSNull(), "count": $0.count, "wall_ms": ms($0.wall), "cpu_ms": ms($0.cpu)]
        }
        let causeRows: [[String: Any]] = causes.sorted { ($0.value.wall, $0.key) > ($1.value.wall, $1.key) }.map {
            ["cause": $0.key, "count": $0.value.count, "wall_ms": ms($0.value.wall), "cpu_ms": ms($0.value.cpu), "longest_ms": ms($0.value.longest)]
        }
        let longRows: [[String: Any]] = long.map { firing in
            let events: [[String: Any]] = firing.before.map {
                ["ms_before": ms(firing.start - $0.at), "tab": $0.tab, "event": $0.event]
            }
            return ["start_uptime_ns": (firing.start * 1e9).rounded(), "wall_ms": ms(firing.wall), "cpu_ms": ms(firing.cpu), "before": events]
        }
        return [
            "firings": buckets.reduce(0) { $0 + $1.count }, "wall_ms": ms(buckets.reduce(0) { $0 + $1.wall }),
            "cpu_ms": ms(buckets.reduce(0) { $0 + $1.cpu }), "long_from_ms": ms(Self.longFrom),
            "long": causes.values.reduce(0) { $0 + $1.count }, "waited": waited, "waited_ms": ms(waitedSeconds),
            "buckets": bucketRows, "by_cause": causeRows, "long_firings": longRows,
        ]
    }
}
