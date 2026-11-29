import CmuxNextDesignTokens
#if DEBUG || CMUX_BENCH_HOOKS
/// When the later keys of one frame strip go in (`debug.new_tab {action: "frame_strip"}` with `repeat`).
///
/// A key's own work runs inside its send. A person's second key does not come later because that work is long, so
/// a later key is due a whole number of intervals after the first key WENT IN, not after the key before it returned:
///
/// ```swift
/// let keys = FrameStripKeyRepeat(intervalMilliseconds: 100)
/// keys.delay(beforeKey: 1, elapsed: .milliseconds(34))  // 66 ms: the first key's work took 34 of the 100
/// ```
///
/// The schedule is cmux-design-core's `window.frameStripKeyRepeat` (`src/window/key_repeat.rs`).
public nonisolated struct FrameStripKeyRepeat: Sendable, Equatable {
    /// The time between two keys (1 ms at least).
    public let interval: Duration

    /// The keys of a strip whose `repeat_interval_ms` is `intervalMilliseconds`.
    ///
    /// - Parameter intervalMilliseconds: The strip's `repeat_interval_ms`; 40 ms when the caller gave none.
    public init(intervalMilliseconds: Double?) {
        let request = Request(intervalMs: intervalMilliseconds)
        let fallback = Reply(intervalMs: max(1, Int((intervalMilliseconds ?? 40).rounded())), delayMs: 0)
        let reply: Reply = DesignCore().value("window.frameStripKeyRepeat", request, else: fallback)
        interval = .milliseconds(reply.intervalMs)
    }

    /// The time from now to a later key, asked when the key before it returned from its send.
    ///
    /// - Parameters:
    ///   - index: The key: 1 is the second key of the strip.
    ///   - elapsed: The time since the first key went in (taken before that key's own work).
    /// - Returns: The time from now at which the key goes in: zero when it is due already (the keys before it took longer).
    public func delay(beforeKey index: Int, elapsed: Duration) -> Duration {
        let parts = (interval.components, elapsed.components)
        let milliseconds = { (part: (seconds: Int64, attoseconds: Int64)) in
            Double(part.seconds) * 1_000 + Double(part.attoseconds) / 1e15
        }
        let request = Request(intervalMs: milliseconds(parts.0), index: index, elapsedMs: milliseconds(parts.1))
        let reply: Reply = DesignCore().value("window.frameStripKeyRepeat", request, else: Reply(intervalMs: 0, delayMs: 0))
        return .milliseconds(reply.delayMs)
    }

    /// `window.frameStripKeyRepeat`'s wire shapes.
    private nonisolated struct Request: Encodable, Sendable {
        var intervalMs: Double?
        var index = 0
        var elapsedMs: Double = 0
    }

    private nonisolated struct Reply: Decodable, Sendable {
        var intervalMs: Int
        var delayMs: Double
    }
}
#endif
