public import AppKit
import CmuxNextCompat
import CmuxNextWakeups

/// `perf.input_latency`: each real key press, from its event time to the display time of the first frame that can
/// show what the app did with it, recorded passively while a run is on (goal chats-flat-at-any-length; Leo
/// 2026-11-29: "ya ok i'd like us to aim for smooth 120hz tbh").
///
/// Per key it keeps two times, both on the key event's clock (`NSEvent.timestamp`, `CLOCK_UPTIME_RAW` seconds, the
/// `CACurrentMediaTime` base):
/// - `dispatch`: event time to the end of the main run-loop turn that handled the key (after Core Animation's commit
///   of that turn: the main thread's whole share of the key, queueing behind other work included);
/// - `frame`: event time to the `targetTimestamp` of the first display-link frame whose callback runs after that
///   turn ended: the display time of the earliest frame an in-process layer change from the key can be in.
///
/// What it does not see: a surface that draws in another process after the main thread hands the key on (the chat
/// page in Chromium, a Ghostty terminal's IOSurface) can show the glyph frames after `frame`. For the chat composer the
/// page's own key-to-paint (perf.ts, keydown `event.timeStamp`, the same OS event time, to after the frame that drew
/// it) is in `agent.chat.perf`'s `typing`; read both.
///
/// Off (the default, and after `stop`, the run's hour, or the `perf.probes` gate closing) it has no key monitor, no
/// display link and no run-loop observer: `start` makes all three and `stop` removes them, so off costs nothing.
@MainActor
public final class PerfInputLatencyProbe {
    static let maximumRun: Duration = .seconds(3_600)
    private lazy var client = FrameClient(owner: "perf.input_latency", isAnimation: false, on: .app) { [weak self] tick in
        self?.log.frame(callbackAt: CACurrentMediaTime(), target: tick.targetTimestamp, refresh: tick.refreshInterval)
        return true
    }
    private let expiry = DemandTimer(owner: "perf.input_latency.expiry")
    private var observer: CFRunLoopObserver?
    private var keyMonitor: Any?
    private(set) var log = InputLatencyLog()
    /// Whether a run is on; the only thing a key reads while off.
    public private(set) var isRecording = false

    public init() {}

    /// `action`: "start" (clears and records), "stop" (answers, then stops), "reset", anything else reads.
    public func handle(_ params: [String: Any]) -> [String: Any] {
        switch params["action"] as? String ?? "read" {
        case "start":
            log = InputLatencyLog()
            start()
        case "stop":
            let report = report()
            stop()
            return report
        case "reset":
            log = InputLatencyLog()
        default:
            break
        }
        return report()
    }

    /// A key from the run's local monitor, before the app dispatches it.
    func noteKey(eventTime: TimeInterval) {
        guard isRecording else { return }
        log.key(eventTime: eventTime)
    }

    private func start() {
        isRecording = true
        if observer == nil {
            // Last before the main run loop waits, after the turn's Core Animation commit: the key's turn is done.
            let made = MainRunLoopObserver.afterCommitObserver(activities: .beforeWaiting, order: CFIndex.max) { [weak self] _ in
                MainActor.assumeIsolated { self?.log.turnEnded(at: CACurrentMediaTime()) } // main-proof: an observer of the main run loop
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), made, .commonModes)
            observer = made
        }
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let time = event.timestamp
                MainActor.assumeIsolated { self?.noteKey(eventTime: time) } // main-proof: a local event monitor runs on the main thread
                return event
            }
        }
        client.activate()
        expiry.schedule(after: Self.maximumRun) { @MainActor [weak self] in self?.stop() }
    }

    private func stop() {
        isRecording = false
        client.deactivate()
        expiry.cancel()
        if let observer { CFRunLoopObserverInvalidate(observer) }
        observer = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    private func report() -> [String: Any] {
        ["running": isRecording].merging(log.report) { $1 }
    }
}

/// ``PerfInputLatencyProbe``'s record: plain times in, samples out (unit-tested without a display).
public nonisolated struct InputLatencyLog: Sendable {
    static let capacity = 20_000
    /// A key not yet on a frame: its event time and when its main-thread turn ended.
    struct Pending: Sendable { var event: Double; var dispatched: Double? }
    private(set) var pending: [Pending] = []
    private(set) var dispatchMs: [Double] = []
    private(set) var frameMs: [Double] = []
    /// Keys past ``capacity``, counted and not kept.
    private(set) var overflow = 0
    private(set) var refresh: Double = 0

    public init() {}

    mutating func key(eventTime: Double) {
        guard dispatchMs.count + pending.count < Self.capacity else { overflow += 1; return }
        pending.append(Pending(event: eventTime))
    }

    /// The main run loop is about to wait: every key seen so far has been handled.
    mutating func turnEnded(at now: Double) {
        for index in pending.indices where pending[index].dispatched == nil { pending[index].dispatched = now }
    }

    /// A display-link callback at `callbackAt` preparing the frame shown at `target`: every handled key whose turn
    /// ended before it is on that frame.
    mutating func frame(callbackAt now: Double, target: Double, refresh: Double?) {
        if let refresh { self.refresh = refresh }
        var kept: [Pending] = []
        for key in pending {
            guard let dispatched = key.dispatched, dispatched <= now else { kept.append(key); continue }
            dispatchMs.append(max(0, (dispatched - key.event) * 1_000))
            frameMs.append(max(0, (target - key.event) * 1_000))
        }
        pending = kept
    }

    var report: [String: Any] {
        let dispatch = dispatchMs.sorted()
        let frame = frameMs.sorted()
        return [
            "keys": frame.count,
            "pending": pending.count,
            "overflow": overflow,
            "refresh_ms": refresh * 1_000,
            "dispatch_p50_ms": dispatch.sortedPercentile(0.5),
            "dispatch_p99_ms": dispatch.sortedPercentile(0.99),
            "dispatch_max_ms": dispatch.last ?? 0,
            "frame_p50_ms": frame.sortedPercentile(0.5),
            "frame_p95_ms": frame.sortedPercentile(0.95),
            "frame_p99_ms": frame.sortedPercentile(0.99),
            "frame_max_ms": frame.last ?? 0,
            "frame_over_50_ms": frame.filter { $0 > 50 }.count,
            // Keys whose main-thread turn ran past one refresh: each such key held at least one frame back.
            "dispatch_over_refresh": refresh > 0 ? dispatch.filter { $0 > refresh * 1_000 }.count : 0,
            "frame_ms": frameMs.suffix(256).map { ($0 * 100).rounded() / 100 },
        ]
    }
}
