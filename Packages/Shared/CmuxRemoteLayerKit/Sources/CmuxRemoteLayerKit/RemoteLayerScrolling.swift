import AppKit
import ObjectiveC

/// Scroll views in a helper scroll on the main thread, as each scroll event arrives: AppKit's responsive scrolling is
/// turned off for the process.
///
/// Responsive scrolling (`NSScrollView.isCompatibleWithResponsiveScrolling`) takes a trackpad gesture over at its
/// first event and reads the rest of it from the window server's stream for the window under the pointer. The
/// helper's window is never under the pointer: its scrolls come from cmux and are handed to the view under the point
/// (``RemoteLayerInput/scroll(_:)``), so a gesture it took over scrolled once and then waited on the main thread
/// (`nextEventMatchingMask`) for the rest, which never came (2026-12-11, checked on macOS 27). AppKit's main-thread
/// scrolling, the one a scroll view whose class says it is not compatible gets, takes every event as it comes, with the
/// same momentum and rubber band.
///
/// The class property is public and meant to be overridden; the helper sets it for `NSScrollView` and the subclasses
/// that inherit it. A subclass that overrides it to return true keeps responsive scrolling, and its gestures stop after
/// their first event.
enum RemoteLayerScrolling {
    /// The opt-out, made the first time it is read (a lazy `static let` runs once per process).
    private static let mainThreadScrolling: Void = {
        let selector = #selector(getter: NSScrollView.isCompatibleWithResponsiveScrolling)
        guard let method = class_getClassMethod(NSScrollView.self, selector) else { return }
        let notCompatible: @convention(block) (AnyObject) -> Bool = { _ in false }
        method_setImplementation(method, imp_implementationWithBlock(notCompatible))
    }()

    /// Turns responsive scrolling off; once per process, before any scroll.
    static func useMainThreadScrolling() {
        _ = mainThreadScrolling
    }
}
