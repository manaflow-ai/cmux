#if DEBUG
// The DEV build's dev knobs (Leo, 2026-12-10: "i want to also have it be really easy to run through some
// debug/dev build specific settings that would be useful, e.g. at high load or whatever as options").
// The catalog, the presets, validation and the plan live in Rust (cmux-config `dev_knobs.rs`); these are
// the small pure decisions of the Swift appliers that apply a plan, kept here so they are tested alone:
// which helper processes to stop and start, what the network shaping does to one request, and the frame
// time overlay's numbers. A Debug compile only: NIGHTLY and Release have none of it.

/// The helper processes to stop and start when a new plan arrives: a process restarts only when its argv
/// changed, so editing one knob never restarts a helper another knob runs.
public nonisolated struct DevKnobsProcessDiff: Equatable, Sendable {
    /// The ids to stop (gone from the plan, or with a new argv).
    public var stop: [String]
    /// The processes to start, in plan order.
    public var start: [(id: String, argv: [String])]

    /// - Parameters:
    ///   - running: The argv of each process running now, by id.
    ///   - planned: The plan's processes, in order (`devKnobs.plan`'s `processes`).
    public init(running: [String: [String]], planned: [(id: String, argv: [String])]) {
        let wanted = Dictionary(planned.map { ($0.id, $0.argv) }, uniquingKeysWith: { first, _ in first })
        stop = running.keys.sorted().filter { wanted[$0] != running[$0] }
        start = planned.filter { running[$0.id] != $0.argv }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.stop == rhs.stop && lhs.start.map(\.id) == rhs.start.map(\.id) && lhs.start.map(\.argv) == rhs.start.map(\.argv)
    }
}

/// The plan's `network` (`{offline, latency_ms, jitter_ms, loss_pct}`) and whether each request is logged:
/// what the app does to its own URLSession requests (CmuxEgress sessions) in a DEV build.
public nonisolated struct DevNetworkShape: Equatable, Sendable {
    public var offline = false
    public var latencyMs = 0
    public var jitterMs = 0
    public var lossPct = 0
    /// `log.network`: nil leaves the requests unlogged; `info`, `debug` or `trace` logs each one.
    public var logLevel: String?

    public init(offline: Bool = false, latencyMs: Int = 0, jitterMs: Int = 0, lossPct: Int = 0, logLevel: String? = nil) {
        self.offline = offline
        self.latencyMs = max(0, latencyMs)
        self.jitterMs = max(0, jitterMs)
        self.lossPct = min(100, max(0, lossPct))
        self.logLevel = logLevel
    }

    /// Whether any request is touched: shaped or logged.
    public var isActive: Bool { offline || latencyMs > 0 || jitterMs > 0 || lossPct > 0 || logLevel != nil }

    /// What happens to one request.
    public enum Decision: Equatable, Sendable {
        /// Fails at once as with no network (`NSURLErrorNotConnectedToInternet`).
        case offline
        /// Fails after the delay as a dropped connection (`NSURLErrorNetworkConnectionLost`).
        case drop(delayMs: Int)
        /// Goes out after the delay.
        case pass(delayMs: Int)
    }

    /// One request's fate: offline fails all; otherwise the latency plus up to the jitter, and `lossPct` of
    /// requests dropped after that wait.
    public func decide(using random: inout some RandomNumberGenerator) -> Decision {
        if offline { return .offline }
        let delay = latencyMs + (jitterMs > 0 ? Int.random(in: 0...jitterMs, using: &random) : 0)
        if lossPct > 0, Int.random(in: 0..<100, using: &random) < lossPct { return .drop(delayMs: delay) }
        return .pass(delayMs: delay)
    }
}

/// The frame time overlay's numbers over the last ``capacity`` display-link intervals: frames per second
/// and the p50 and p95 frame time.
public nonisolated struct DevFrameStats: Equatable, Sendable {
    public static let capacity = 120
    private var intervals: [Double] = []
    private var next = 0

    public init() {}

    /// Adds one interval between two display-link ticks, in ms. Non-positive or non-finite ones are dropped.
    public mutating func add(_ ms: Double) {
        guard ms > 0, ms.isFinite else { return }
        if intervals.count < Self.capacity {
            intervals.append(ms)
        } else {
            intervals.replaceSubrange(next..<(next + 1), with: CollectionOfOne(ms))
        }
        next = (next + 1) % Self.capacity
    }

    public mutating func reset() {
        intervals.removeAll(keepingCapacity: true)
        next = 0
    }

    public var count: Int { intervals.count }

    /// `(fps, p50 ms, p95 ms)`, nil before the first interval.
    public var summary: (fps: Double, p50: Double, p95: Double)? {
        guard !intervals.isEmpty else { return nil }
        let sorted = intervals.sorted()
        let mean = sorted.reduce(0, +) / Double(sorted.count)
        return (1_000 / mean, Self.percentile(sorted, 0.50), Self.percentile(sorted, 0.95))
    }

    /// The nearest-rank percentile of an ascending list.
    static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        let rank = (p * Double(sorted.count)).rounded(.up).saturatedInteger(Int.self) ?? 0
        let offset = min(sorted.count - 1, max(0, rank - 1))
        return sorted.dropFirst(offset).first ?? 0
    }
}
#endif
