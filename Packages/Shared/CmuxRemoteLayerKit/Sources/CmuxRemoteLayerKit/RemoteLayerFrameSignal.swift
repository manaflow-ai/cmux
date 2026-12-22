import CmuxRemoteLayerWire
import CoreFoundation
import Foundation

/// Tells cmux when the helper's picture may have changed (PROTOCOL.md, "Showing each frame"). The window server puts a
/// helper's commit on screen through cmux's `CALayerHost` only when cmux's own window commits too, so without this a
/// helper's view changing while nothing in cmux does (a slider dragged in the pane) stood still on screen for seconds
/// (2026-12-11).
///
/// It runs `signal` when the main run loop is about to wait, after Core Animation has committed that pass's changes:
/// every commit is followed by one before the thread sleeps. In every common mode, so AppKit's tracking loops (a slider
/// or a menu following the pointer) signal too. At most once per `interval` (a refresh of the pane's screen): a drag
/// ran the run loop about three times per event, 170 to 310 signals a second for a screen that shows 60 pictures
/// (2026-12-11). A pass inside the interval schedules one signal at its end, so a burst's last commit is never left
/// unsignalled. An idle helper's run loop sleeps and signals nothing. It stops when released.
@MainActor
final class RemoteLayerFrameSignal {
    /// Core Animation commits a pass's implicit transaction at order 2,000,000 before the run loop waits; this runs
    /// right after it, so the commit is already on its way to the window server when cmux hears of it.
    static let order: CFIndex = 2_000_001

    private let observer: CFRunLoopObserver
    private let signal: @MainActor () -> Void
    private let interval: @MainActor () -> TimeInterval
    private let now: @MainActor () -> TimeInterval
    /// The latency trace of the pane this signals for (``RemoteLayerLatencyTrace``), read at each mark.
    private let trace: @MainActor () -> RemoteLayerLatencyTrace
    /// When `signal` last ran (``now``).
    private var lastSignal: TimeInterval?
    /// Wakes the run loop at the interval's end, for passes inside it: that pass signals.
    private var trailing: Timer?

    /// `interval`: the least time between two signals, read at each pass. `now`: the clock, in seconds. `trace`: the
    /// pane's latency trace.
    init(interval: @escaping @MainActor () -> TimeInterval,
         now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         trace: @escaping @MainActor () -> RemoteLayerLatencyTrace = { RemoteLayerLatencyTrace(pane: 0) },
         _ signal: @escaping @MainActor () -> Void) {
        self.signal = signal
        self.interval = interval
        self.now = now
        self.trace = trace
        weak var weakSelf: RemoteLayerFrameSignal?
        observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, Self.order) { _, _ in
            // main-proof: the observer is added to the main run loop only (below), so it runs on the main thread
            MainActor.assumeIsolated { weakSelf?.passEnded() }
        }
        weakSelf = self
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    isolated deinit {
        CFRunLoopObserverInvalidate(observer)  // removes it from the run loop
        trailing?.invalidate()
    }

    /// A signal is scheduled for the end of the interval.
    var trailingScheduled: Bool { trailing != nil }

    /// A pass of the run loop ended (it is about to wait).
    func passEnded() {
        let time = now()
        let due = (lastSignal ?? -.infinity) + interval()
        guard time < due else {
            lastSignal = time
            trailing?.invalidate()
            trailing = nil
            signal()
            trace().mark("helper.signal")
            return
        }
        guard trailing == nil else { return }
        trace().mark("helper.deferred")
        let timer = Timer(timeInterval: due - time, repeats: false) { [weak self] _ in
            // main-proof: the timer is added to the main run loop only (below), so it fires on the main thread
            MainActor.assumeIsolated { self?.intervalEnded() }
        }
        RunLoop.main.add(timer, forMode: .common)
        trailing = timer
    }

    /// The trailing timer fired: the pass it woke signals, whatever the clock reads (a timer may fire a hair before
    /// the uptime it was set for).
    func intervalEnded() {
        trailing = nil
        lastSignal = nil
    }
}
