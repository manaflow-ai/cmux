import CmuxNextCompat
import Darwin

/// How many times each catalog interval ended, and how long they took, since launch: the always-on
/// pass counters behind `perf.counters` (Leo, 2026-11-30: "have good tools (hell even have cmux doctor
/// or some shit) output useful logs and timing measurements and be able to see where our frames and
/// cpu/ram go").
///
/// Every ``Signposter`` end of a committed interval adds to its mirror's tally (the app's:
/// `SignpostMetricKitMirror.shared.tally`), so a pass that already has a signpost
/// (`stall.sidebar_rows`, `action.perform`, `key.scroll_frame`...) is counted in every build with no new
/// call site and no dSYM. Cost per interval: one `CLOCK_UPTIME_RAW` read at the begin and the end, and one
/// uncontended lock around three adds (tens of nanoseconds; intervals are per user event or per frame,
/// never per pane per frame, per ``Signposter``'s rule). A missed commit or a nested-loop end is not
/// counted: its length is idle or the person's dwell, not work.
///
/// Readers take ``snapshot()`` (cumulative counts and totals, which they diff) and ``drainMax()`` (the
/// longest interval of each name since the previous drain: one drainer, the perf counter sampler).
public final class SignpostTally: Sendable {
    /// One name's totals.
    public struct Entry: Sendable, Equatable {
        public var count: UInt64 = 0
        public var totalNanos: UInt64 = 0
        public var maxNanos: UInt64 = 0

        public init(count: UInt64 = 0, totalNanos: UInt64 = 0, maxNanos: UInt64 = 0) {
            self.count = count
            self.totalNanos = totalNanos
            self.maxNanos = maxNanos
        }
    }

    /// Every name ended so far. A dictionary write per end: the catalog is small and ends are per event.
    private let entries = Mutex<[SignpostName: Entry]>([:])

    public init() {}

    /// The clock intervals are measured on (`CLOCK_UPTIME_RAW` nanoseconds).
    @inline(__always)
    public static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    /// Adds one ended interval of `name` that began at `beganNanos` (``now()``).
    public func record(_ name: SignpostName, beganNanos: UInt64, endedNanos: UInt64 = SignpostTally.now()) {
        guard beganNanos != 0 else { return }
        let nanos = endedNanos > beganNanos ? endedNanos - beganNanos : 0
        entries.withLock { all in
            var entry = all[name] ?? Entry()
            entry.count &+= 1
            entry.totalNanos &+= nanos
            entry.maxNanos = max(entry.maxNanos, nanos)
            all[name] = entry
        }
    }

    /// Every name ever ended, with its cumulative count and total; `maxNanos` is the longest since the last
    /// ``drainMax()``.
    public func snapshot() -> [SignpostName: Entry] {
        entries.withLock { $0 }
    }

    /// ``snapshot()``, and every name's longest interval starts over from zero.
    public func drainMax() -> [SignpostName: Entry] {
        entries.withLock { all in
            let copy = all
            all = all.mapValues { Entry(count: $0.count, totalNanos: $0.totalNanos) }
            return copy
        }
    }
}
