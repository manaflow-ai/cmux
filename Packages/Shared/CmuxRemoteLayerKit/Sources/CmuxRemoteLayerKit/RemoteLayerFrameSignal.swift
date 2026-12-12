import CoreFoundation
import Foundation

/// Tells cmux when the helper's picture may have changed (PROTOCOL.md, "Showing each frame"). The window server puts a
/// helper's commit on screen through cmux's `CALayerHost` only when cmux's own window commits too, so without this a
/// helper's view changing while nothing in cmux does (a slider dragged in the pane) stood still on screen for seconds
/// (2026-12-11).
///
/// It runs `signal` each time the main run loop is about to wait, after Core Animation has committed that pass's
/// changes: every commit is followed by one before the thread sleeps. In every common mode, so AppKit's tracking loops
/// (a slider or a menu following the pointer) signal too. An idle helper's run loop sleeps and signals nothing. It stops
/// when released.
@MainActor
final class RemoteLayerFrameSignal {
    /// Core Animation commits a pass's implicit transaction at order 2,000,000 before the run loop waits; this runs
    /// right after it, so the commit is already on its way to the window server when cmux hears of it.
    static let order: CFIndex = 2_000_001

    private let observer: CFRunLoopObserver
    private let signal: @MainActor () -> Void

    init(_ signal: @escaping @MainActor () -> Void) {
        self.signal = signal
        weak var weakSelf: RemoteLayerFrameSignal?
        observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, Self.order) { _, _ in
            // main-proof: the observer is added to the main run loop only (below), so it runs on the main thread
            MainActor.assumeIsolated { weakSelf?.signal() }
        }
        weakSelf = self
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    isolated deinit { CFRunLoopObserverInvalidate(observer) }  // removes it from the run loop
}
