import CoreFoundation
import Foundation

/// AppKit's tracking loops (a menu, a control following the mouse) run the main run loop in its event-tracking mode;
/// this tells `changed` when one starts (true) and ends (false). It stops watching when released.
@MainActor
final class RemoteLayerTrackingLoops {
    private let observer: CFRunLoopObserver

    init(_ changed: @escaping @MainActor (Bool) -> Void) {
        let activities = CFRunLoopActivity.entry.rawValue | CFRunLoopActivity.exit.rawValue
        observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { _, activity in
            // main-proof: the observer is added to the main run loop only (below), so it runs on the main thread
            MainActor.assumeIsolated { changed(activity == .entry) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, CFRunLoopMode(RunLoop.Mode.eventTracking.rawValue as CFString))
    }

    isolated deinit { CFRunLoopObserverInvalidate(observer) }  // removes it from the run loop
}
