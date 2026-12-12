import CmuxNextCompat
import Darwin

/// Sums every ``Signposter`` interval in-process while a recording is on, so the app itself can say
/// which pass took how much of the main thread (`perf.record`, `cmux app perf doctor --record`), with
/// no `log stream`, Instruments or dSYM step.
///
/// Leo, 2026-11-30: "have good tools (hell even have cmux doctor or some stuff) output useful logs and
/// timing measurements and be able to see where our frames and cpu/ram go".
///
/// Off (the default, and on every launch): one relaxed atomic load per interval begin, as
/// ``SignpostMetricKitMirror``. On: one clock read at the begin and one lock per end, adding the
/// interval to its name's count, total and maximum. ``SignpostName/stallMainTask`` intervals are kept
/// per owner (`stall.main_task owner=<owner>`), so a recording names the batch or control method that
/// ran. Intervals a ``CommitBoundary`` missed and ones spanning a nested run loop are idle time, not
/// work, and are left out. Nothing leaves the process: a reader asks for a ``Snapshot``.
public final class SignpostTally: Sendable {
    /// The tally every ``Signposter`` reads.
    // singleton-allow: Signposter's static per-category handles (read at every interval, with no injection path) must all see one switch, as SignpostMetricKitMirror.shared.
    public static let shared = SignpostTally()

    /// One name's intervals in the window.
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

    /// What a recording holds: its window so far and each key's sums, the largest total first.
    public struct Snapshot: Sendable, Equatable {
        public var recording: Bool
        public var windowNanos: UInt64
        public var entries: [(key: String, entry: Entry)]

        public static func == (lhs: Snapshot, rhs: Snapshot) -> Bool {
            lhs.recording == rhs.recording && lhs.windowNanos == rhs.windowNanos
                && lhs.entries.map(\.key) == rhs.entries.map(\.key) && lhs.entries.map(\.entry) == rhs.entries.map(\.entry)
        }
    }

    private struct State {
        var startedAt: UInt64 = 0
        var stoppedAt: UInt64 = 0
        var entries: [String: Entry] = [:]
    }

    private let on = Atomic<Bool>(false)
    private let state = Mutex(State())
    private let clock: @Sendable () -> UInt64

    /// - Parameter clock: Uptime nanoseconds (tests pass their own).
    init(clock: @escaping @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }) {
        self.clock = clock
    }

    /// Whether intervals are being summed.
    public var isOn: Bool { on.load(ordering: .relaxed) }

    /// Clears the sums and starts a recording window now.
    public func start() {
        let now = clock()
        state.withLock { $0 = State(startedAt: now) }
        on.store(true, ordering: .relaxed)
    }

    /// Ends the recording window; the sums stay readable until the next ``start()``.
    @discardableResult
    public func stop() -> Snapshot {
        on.store(false, ordering: .relaxed)
        let now = clock()
        state.withLock { if $0.stoppedAt == 0, $0.startedAt != 0 { $0.stoppedAt = now } }
        return snapshot()
    }

    /// The window so far (or the last one, once stopped) and its sums.
    public func snapshot() -> Snapshot {
        let recording = isOn
        return state.withLock { state in
            // The clock is read under the lock, so a start() racing this read never leaves now before startedAt.
            let end = state.stoppedAt != 0 ? state.stoppedAt : clock()
            let window = state.startedAt == 0 || end < state.startedAt ? 0 : end - state.startedAt
            let entries = state.entries.sorted { $0.value.totalNanos != $1.value.totalNanos
                ? $0.value.totalNanos > $1.value.totalNanos : $0.key < $1.key }
            return Snapshot(recording: recording, windowNanos: window, entries: entries.map { (key: $0.key, entry: $0.value) })
        }
    }

    /// The begin's uptime while on, else 0 (the interval is not summed).
    func begin() -> UInt64 {
        guard isOn else { return 0 }
        return clock()
    }

    /// Adds an interval that began at `startNanos` (0: it began while off) under `name`, or under
    /// `name` and `detail` when there is one.
    func end(_ name: SignpostName, startNanos: UInt64, detail: String?) {
        guard startNanos != 0 else { return }
        let now = clock()
        let key = detail.map { "\(name.description) \($0)" } ?? name.description
        state.withLock { state in
            // An interval begun before this window started, or ended after it stopped, is not in it.
            guard startNanos >= state.startedAt, state.stoppedAt == 0, now >= startNanos else { return }
            let nanos = now - startNanos
            var entry = state.entries[key] ?? Entry()
            entry.count &+= 1
            entry.totalNanos &+= nanos
            entry.maxNanos = max(entry.maxNanos, nanos)
            state.entries[key] = entry
        }
    }
}
