import CoreFoundation
import Foundation

/// AppKit's tracking loops (a menu, a control following the mouse) run the main run loop in its event-tracking mode,
/// one pass per event; this tells `changed` once when a loop starts (true) and once when it ends (false): when the run
/// loop is back in its default or modal-panel mode, not at every pass. It stops watching when released.
@MainActor
final class RemoteLayerTrackingLoops {
    private let observer: CFRunLoopObserver
    private var tracking = false
    private var endCheckQueued = false
    private let changed: @MainActor (Bool) -> Void

    init(_ changed: @escaping @MainActor (Bool) -> Void) {
        self.changed = changed
        let activities = CFRunLoopActivity.entry.rawValue | CFRunLoopActivity.exit.rawValue
        weak var weakSelf: RemoteLayerTrackingLoops?
        observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { _, activity in
            // main-proof: the observer is added to the main run loop only (below), so it runs on the main thread
            MainActor.assumeIsolated { activity == .entry ? weakSelf?.entered() : weakSelf?.exited() }
        }
        weakSelf = self
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, CFRunLoopMode(RunLoop.Mode.eventTracking.rawValue as CFString))
    }

    isolated deinit { CFRunLoopObserverInvalidate(observer) }  // removes it from the run loop

    private func entered() {
        guard !tracking else { return }
        tracking = true
        changed(true)
    }

    /// A pass ended; the loop has ended only once the main run loop runs in its default mode again, or in a modal
    /// panel's (a button whose action runs an alert, a menu opened in a modal).
    private func exited() {
        guard tracking, !endCheckQueued else { return }
        endCheckQueued = true
        RunLoop.main.perform(inModes: [.default, .modalPanel]) { [weak self] in
            // main-proof: blocks performed on RunLoop.main run on the main thread
            MainActor.assumeIsolated {
                guard let self else { return }
                self.endCheckQueued = false
                guard self.tracking else { return }
                self.tracking = false
                self.changed(false)
            }
        }
    }
}
