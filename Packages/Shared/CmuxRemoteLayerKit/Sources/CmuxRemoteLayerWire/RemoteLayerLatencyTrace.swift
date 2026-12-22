import Darwin
import os

/// The hops of one input through a pane, as signpost events and debug log lines that both cmux and a helper write
/// (subsystem `com.cmux.remote-layer`, category `latency`): where a click's time goes between cmux taking it and the
/// helper's new picture on screen. Each line carries the hop, the input's `seq` when it has one, and the host clock
/// in nanoseconds (`CLOCK_UPTIME_RAW`), so lines from the two processes line up. Neither costs anything
/// unless Instruments records or `log stream --level debug --style ndjson --predicate 'subsystem ==
/// "com.cmux.remote-layer" && category == "latency"'` reads, so it works in any build, a shipped one too.
/// The helper's own work (its handler and Core Animation commit) is the time between `helper.posted` and the
/// `helper.signal` after it; the rest is cmux and the SDK.
///
/// Hops: `cmux.input` (cmux took the event; `ev` is the event's own time), `cmux.sent`, `helper.recv`,
/// `helper.posted`, `helper.signal` (the run loop pass after a commit told cmux), `helper.deferred` (a pass inside the
/// signal interval waits for its end), `cmux.frame`, `cmux.step` (cmux's window commits a step over the picture),
/// `cmux.refresh` (the display refresh after it).
public struct RemoteLayerLatencyTrace {
    public init() {}
    static let log = Logger(subsystem: "com.cmux.remote-layer", category: "latency")
    static let signposter = OSSignposter(subsystem: "com.cmux.remote-layer", category: "latency")
    /// The host clock in nanoseconds: `mach_absolute_time`'s clock, the one `NSEvent.timestamp` and a screen
    /// capture's display time count in.
    public static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    /// Records `hop` now, for input `seq` (0: none) and an event time `event` in seconds of uptime (0: none).
    public static func mark(_ hop: StaticString, seq: UInt64 = 0, event: Double = 0) {
        let t = now()
        signposter.emitEvent(hop, "seq=\(seq)")
        log.debug("hop=\(hop, privacy: .public) seq=\(seq, privacy: .public) t=\(t, privacy: .public) ev=\(event, privacy: .public)")
    }
}
