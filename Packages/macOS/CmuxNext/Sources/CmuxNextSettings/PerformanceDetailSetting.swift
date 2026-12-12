/// `diagnostics.performanceDetail` in cmux-next.json: whether this Mac records where its main thread's time
/// goes while cmux runs (Settings > Privacy and Security > Performance Detail): the perf probes stay on with
/// no expiry and `perf.record` keeps a window open (`PerfProbes.setStanding`), so `cmux app perf doctor`
/// names each pass's share and lists the stalls over 100 ms with their stacks. Off by default; nothing is
/// written to disk or sent. Agents may not change it (`AgentRefusal.privacy`).
///
/// Leo, 2026-11-30: "we should be able to keep having opt in logs and whatever and have good tools (hell even
/// have cmux doctor or some shit) output useful logs and timing measurements and be able to see where our
/// frames and cpu/ram go".
///
/// Read from the snapshot's document, not stored: a value that is not `true` is off.
public nonisolated struct PerformanceDetailSetting: Sendable {
    // `configPath` and `fallback` (off) are generated from schemas/settings/source/hang-reports.json.

    /// Makes the value from its parts.
    public init() {}

    /// The value in `root`: `true` only for a literal `true`.
    public func value(in root: JSONValue) -> Bool {
        root.value(at: Self.configPath)?.boolValue ?? Self.fallback
    }
}
