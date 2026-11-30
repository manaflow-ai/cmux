public import AppKit
import CmuxNextWakeups

/// The two main-thread taps a key-latency measure reads (`perf.input_latency`, `perf.drive.keys`): the end of each
/// main run-loop turn, after its Core Animation commit, and each key-down the app dispatches, before it handles it.
/// Their callbacks run on the main thread; this seam hands them on as main-actor calls.
@MainActor
final class KeyTimingTaps {
    private var observer: CFRunLoopObserver?
    private var keyMonitor: Any?

    /// Installs both taps once: `turnEnded` gets each turn's end (`CACurrentMediaTime`), `keyDown` each key-down's
    /// event time (`NSEvent.timestamp`, the same clock).
    func install(turnEnded: @escaping @MainActor @Sendable (CFTimeInterval) -> Void,
                 keyDown: @escaping @MainActor @Sendable (TimeInterval) -> Void) {
        if observer == nil {
            // Last before the main run loop waits, after the turn's Core Animation commit: the key's turn is done.
            let made = MainRunLoopObserver.afterCommitObserver(activities: .beforeWaiting, order: CFIndex.max) { _ in
                MainActor.assumeIsolated { turnEnded(CACurrentMediaTime()) } // main-proof: an observer of the main run loop
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), made, .commonModes)
            observer = made
        }
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                let time = event.timestamp
                MainActor.assumeIsolated { keyDown(time) } // main-proof: a local event monitor runs on the main thread
                return event
            }
        }
    }

    func remove() {
        if let observer { CFRunLoopObserverInvalidate(observer) }
        observer = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }
}
