import CmuxRemoteLayerWire
import CoreFoundation
import Foundation

/// Tells cmux when the helper's picture may have changed (PROTOCOL.md, "Showing each frame"). The window server puts a
/// helper's commit on screen through cmux's `CALayerHost` only when cmux's own window commits too, so without this a
/// helper's view changing while nothing in cmux does (a slider dragged in the pane) stood still on screen for seconds
/// (2026-12-11).
///
/// It runs `signal` after a pass of the main run loop (``RemoteLayerFrameClock``), at most once per `interval` (a
/// refresh of the pane's screen): a drag ran the run loop about three times per event, 170 to 310 signals a second for
/// a screen that shows 60 pictures (2026-12-11). A pass inside the interval leaves the signal owed, and the clock wakes
/// the run loop at the interval's end for it, so a burst's last commit is never left unsignalled. It stops when
/// released.
@MainActor
final class RemoteLayerFrameSignal {
    let clock: RemoteLayerFrameClock
    private let signal: @MainActor () -> Void
    private let interval: @MainActor () -> TimeInterval
    /// The latency trace of the pane this signals for (``RemoteLayerLatencyTrace``), read at each mark.
    private let trace: @MainActor () -> RemoteLayerLatencyTrace
    /// When `signal` last ran, by the clock; nil: the next pass signals.
    private var lastSignal: TimeInterval?
    /// When the signal a pass inside the interval left owed is due.
    private(set) var owed: TimeInterval?

    /// `clock`: the one its helper's panes share, or one of its own. `interval`: the least time between two signals,
    /// read at each pass. `trace`: the pane's latency trace.
    init(clock: RemoteLayerFrameClock = RemoteLayerFrameClock(),
         interval: @escaping @MainActor () -> TimeInterval,
         trace: @escaping @MainActor () -> RemoteLayerLatencyTrace = { RemoteLayerLatencyTrace(pane: 0) },
         _ signal: @escaping @MainActor () -> Void) {
        self.clock = clock
        self.signal = signal
        self.interval = interval
        self.trace = trace
        clock.add(self)
    }

    /// A pass of the run loop ended at `time`: signals, or owes the signal until the interval's end.
    func passEnded(at time: TimeInterval) {
        let due = (lastSignal ?? -.infinity) + interval()
        guard time < due else {
            lastSignal = time
            owed = nil
            signal()
            trace().mark("helper.signal")
            return
        }
        guard owed == nil else { return }
        trace().mark("helper.deferred")
        owed = due
    }

    /// The clock's timer woke the run loop for the signals due by `time`: the pass it woke signals for them, and for
    /// every pane that owes nothing, which would otherwise owe one for that very pass and set the timer again.
    func timerFired(due time: TimeInterval) {
        if let owed, owed > time { return }
        lastSignal = nil
    }
}

/// The run loop passes and the timer the frame signals of one helper share.
///
/// Its observer runs when the main run loop is about to wait, after Core Animation has committed that pass's changes:
/// every commit is followed by one before the thread sleeps. In every common mode, so AppKit's tracking loops (a slider
/// or a menu following the pointer) signal too. An idle helper's run loop sleeps and signals nothing.
///
/// One for all panes of a helper. Each pane's signal had its own timer, and a pass one's timer woke fell inside the
/// other's interval: that pane then set its own timer, whose pass made the first set one again. An idle helper with two
/// panes woke 30 to 60 times a second from the first drag or keystroke on, for good (2026-12-22).
@MainActor
final class RemoteLayerFrameClock {
    /// Core Animation commits a pass's implicit transaction at order 2,000,000 before the run loop waits; this runs
    /// right after it, so the commit is already on its way to the window server when cmux hears of it.
    static let order: CFIndex = 2_000_001

    private let observer: CFRunLoopObserver
    private let mode: RunLoop.Mode
    private let now: @MainActor () -> TimeInterval
    private struct Member { weak var signal: RemoteLayerFrameSignal? }
    private var members: [Member] = []
    private var signals: [RemoteLayerFrameSignal] { members.compactMap(\.signal) }
    /// Wakes the run loop when the first owed signal is due.
    private var timer: (due: TimeInterval, timer: Timer)?

    /// `mode`: the run loop mode it works in (a test's own, so nothing else wakes it). `now`: the clock, in seconds.
    init(mode: RunLoop.Mode = .common, now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.mode = mode
        self.now = now
        weak var weakSelf: RemoteLayerFrameClock?
        observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, Self.order) { _, _ in
            // main-proof: the observer is added to the main run loop only (below), so it runs on the main thread
            MainActor.assumeIsolated { weakSelf?.passEnded() }
        }
        weakSelf = self
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, CFRunLoopMode(mode.rawValue as CFString))
    }

    isolated deinit {
        CFRunLoopObserverInvalidate(observer)  // removes it from the run loop
        timer?.timer.invalidate()
    }

    func add(_ signal: RemoteLayerFrameSignal) {
        members.removeAll { $0.signal == nil }
        members.append(Member(signal: signal))
    }

    /// When the timer wakes the run loop next, by the clock; nil: nothing is owed, and the run loop may sleep.
    var nextWake: TimeInterval? { timer?.due }

    /// A pass of the run loop ended (it is about to wait).
    func passEnded() {
        let time = now()
        let open = signals
        for signal in open { signal.passEnded(at: time) }
        let due = open.compactMap(\.owed).min()
        guard due != timer?.due else { return }
        timer?.timer.invalidate()
        timer = nil
        guard let due else { return }
        let next = Timer(timeInterval: due - time, repeats: false) { [weak self] _ in
            // main-proof: the timer is added to the main run loop only (below), so it fires on the main thread
            MainActor.assumeIsolated { self?.timerFired() }
        }
        RunLoop.main.add(next, forMode: mode)
        timer = (due, next)
    }

    /// The timer fired: the pass it woke signals, whatever the clock reads (a timer may fire a hair before the uptime
    /// it was set for).
    func timerFired() {
        guard let due = timer?.due else { return }
        timer = nil
        for signal in signals { signal.timerFired(due: due) }
    }
}
