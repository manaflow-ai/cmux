public import Foundation
import CmuxNextCompat

/// The performance flight recorder of DEBUG and bench builds (`#if DEBUG || CMUX_BENCH_HOOKS`; a Release build has
/// these calls and records nothing): resize steps by phase with their real Core Animation commit, display ticks during
/// a gesture, main-thread busy spans over 8 ms with their run-loop stage, app and window activation marks, and the
/// pages a resize sends a new size. An agent reads what happened after a person felt lag: `cmux app call debug.perf`,
/// or the launch's jsonl under `~/Library/Logs/<bundle id>/perf/` (cmuxterm-hq `tools/perf-recorder/perf_pull.py`).
///
/// Recording never waits for disk: a record is a fixed-size ``PerfEvent`` copied into a preallocated ring under one
/// lock (no allocation, about a microsecond). A background queue takes the ring's new records a second after the first
/// one, or at once when the ring is half full, writes them as jsonl (``PerfLine``) and keeps the recent ones for
/// `debug.perf`. An idle app records nothing and wakes nothing. Each step and busy span is also a signpost
/// (`motion.resize_step`, `stall.busy_turn`), so an Instruments trace lines up with the jsonl.
///
/// ```swift
/// PerfRecorder.shared.record(PerfEvent(time: now, kind: .mark, name: PerfRecorder.shared.name("app_active")))
/// ```
public nonisolated final class PerfRecorder: Sendable {
    /// The recorder every DEBUG call site writes to.
    // singleton-allow: one flight recorder per process: the resize steps (CmuxNextDesign), the pages (CmuxNextBrowser),
    // the run-loop observer and `debug.perf` (CmuxNextApp) all write to or read the same ring and file.
    public static let shared = PerfRecorder()

    /// Whether this build records at all (DEBUG and bench builds).
    #if DEBUG || CMUX_BENCH_HOOKS
    public static let isCompiledIn = true
    #else
    public static let isCompiledIn = false
    #endif

    /// A busy span is recorded when the main thread stays awake longer than this (8 ms, about one 120 Hz frame).
    public static let busyThresholdNanos: UInt64 = 8_000_000
    /// A gesture ends when no step began for this long (250 ms, the resize step log's gesture).
    public static let gestureGapNanos: UInt64 = 250_000_000
    /// An activation this soon after a gesture's first step belongs to that gesture (a press that activated the
    /// window; ``PerfRing/activated(at:)``).
    public static let lateActivationNanos: UInt64 = 250_000_000
    /// Records the ring holds; the background queue takes them at half.
    public static let ringCapacity = 16_384

    #if DEBUG || CMUX_BENCH_HOOKS
    /// The ring and its background side: the store owns the ring, so a recorder made in a test drains its own.
    let store = PerfStore(capacity: PerfRecorder.ringCapacity)
    #endif
    private let on = Atomic<Bool>(false)

    init() {}

    /// Whether records are taken now: compiled in and ``start(directory:launch:header:)`` ran.
    public var isOn: Bool { on.load(ordering: .relaxed) }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// Starts recording into `directory/<launch>.jsonl` (made off the main thread, older launches pruned to the cap),
    /// once per launch, from the main thread. Returns the main run loop's busy-span observers (``PerfBusySpans``): keep
    /// them for the launch (dropping them stops the busy spans, nothing else); nil when it had started already.
    ///
    /// - Parameters:
    ///   - directory: `~/Library/Logs/<bundle id>/perf`.
    ///   - launch: The launch's file name, without extension.
    ///   - header: Facts the first line carries (build, tag, commit).
    @MainActor
    public func start(directory: URL, launch: String, header: [String: String]) -> PerfBusySpans? {
        guard !isOn else { return nil }
        store.open(directory: directory, launch: launch, header: header)
        on.store(true, ordering: .relaxed)
        return PerfBusySpans(recorder: self)
    }
    #endif

    /// The interned id of `label` (0 is the empty label). Ids are stable for the launch.
    public func name(_ label: String) -> UInt16 {
        #if DEBUG || CMUX_BENCH_HOOKS
        return store.ring.withLock { $0.intern(label) }
        #else
        return 0
        #endif
    }

    /// Takes one record (nothing while off). `label` names it (interned in the same lock).
    public func record(_ event: PerfEvent, label: String? = nil) {
        #if DEBUG || CMUX_BENCH_HOOKS
        guard isOn else { return }
        let wake = store.ring.withLock { ring in
            var event = event
            if let label { event.name = ring.intern(label) }
            return ring.append(event)
        }
        if let wake { store.wake(wake) }
        #endif
    }

    /// The app or a window became active or key (`app_active`, `window_key`), or stopped being (`app_inactive`,
    /// `window_resign_key`): an activation starts a new "first gesture since activation". `window`: its number, 0 for
    /// the app.
    public func mark(_ label: String, window: Int = 0, activates: Bool) {
        #if DEBUG || CMUX_BENCH_HOOKS
        guard isOn else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let (wake, corrected) = store.ring.withLock { ring in
            let corrected = activates ? ring.activated(at: now) : nil
            var wake = ring.append(PerfEvent(time: now, kind: .mark, name: ring.intern(label), id: UInt64(max(0, window))))
            if let corrected { wake = ring.append(corrected) ?? wake }
            return (wake, corrected)
        }
        if let wake { store.wake(wake) }
        if let corrected {
            Signposter.motion.event(.motionResizeGesture, "gesture=\(corrected.gesture) first=1 activated_after_ms=\(Int(corrected.b))")
        }
        Signposter.switch.event(.switchActivation, "state=\(label) window=\(window)")
        #endif
    }

    /// A gesture's first step: records it with whether it is the first since the last activation, and returns that.
    @discardableResult
    public func gestureBegan(_ gesture: UInt32, kind: PerfStepKind, mode: String) -> Bool {
        #if DEBUG || CMUX_BENCH_HOOKS
        guard isOn else { return false }
        let now = DispatchTime.now().uptimeNanoseconds
        let (wake, first, since) = store.ring.withLock { ring in
            let (first, since) = ring.gestureBegan(gesture, at: now)
            return (ring.append(ring.describeBegin(kind: kind, mode: ring.intern(mode))), first, since)
        }
        if let wake { store.wake(wake) }
        Signposter.motion.event(.motionResizeGesture, "gesture=\(gesture) kind=\(kind.label) first=\(first ? 1 : 0) since_activation_ms=\(Int(since)) mode=\(mode)")
        return first
        #else
        return false
        #endif
    }

    /// The gesture ended (no step for ``gestureGapNanos``) after `steps` steps. Its end is a gap after its last step
    /// (or now, if sooner): ended by the next gesture's first step, it does not take in the idle time between them.
    public func gestureEnded(_ gesture: UInt32, kind: PerfStepKind, steps: Int) {
        #if DEBUG || CMUX_BENCH_HOOKS
        guard isOn else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let wake = store.ring.withLock { ring in
            let end = ring.lastStepAt == 0 ? now : min(now, ring.lastStepAt &+ Self.gestureGapNanos)
            ring.gestureEnded(gesture)
            return ring.append(PerfEvent(time: end, kind: .gesture, stepKind: kind, flags: PerfEvent.gestureEnded, id: UInt64(gesture),
                                         gesture: gesture, a: Double(steps)))
        }
        if let wake { store.wake(wake) }
        #endif
    }

    /// The `debug.perf` answer as JSON, built off the main thread once the ring's newest records reached the store.
    ///
    /// - Parameters:
    ///   - sinceMilliseconds: Only records newer than this many ms ago (nil: every record the store keeps).
    ///   - kinds: Only records of these kinds in `events` (``PerfEvent/Kind`` names; nil: all). The summary reads all.
    ///   - summaryOnly: Leave `events` out.
    public func report(sinceMilliseconds: Double?, kinds: Set<String>?, summaryOnly: Bool) async -> Data {
        #if DEBUG || CMUX_BENCH_HOOKS
        return await store.report(on: isOn, sinceMilliseconds: sinceMilliseconds, kinds: kinds, summaryOnly: summaryOnly)
        #else
        return Data(#"{"on":false,"compiled_in":false}"#.utf8)
        #endif
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// The gesture a record taken now belongs to (0: none) and whether a step began since `since` (uptime ns).
    func gestureState(stepSince since: UInt64) -> (gesture: UInt32, stepped: Bool) {
        store.ring.withLock { ($0.currentGesture, $0.lastStepAt >= since) }
    }
    #endif
}
