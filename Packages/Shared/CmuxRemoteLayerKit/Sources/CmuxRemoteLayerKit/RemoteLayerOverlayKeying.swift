import AppKit
import ObjectiveC

/// Makes a window AppKit opened for the helper (a popover's, a sheet's, an alert's) read as the key window while it
/// has the pane's keyboard, as ``RemoteLayerWindow`` does for the pane's own: such a window never becomes key for
/// real (the helper is never the active app, and the window server would then send it the person's keys), so its
/// default button drew gray, its text field showed no caret and no focus ring.
///
/// `-[NSWindow isKeyWindow]`, a public method, answers true for that one window; every other window gets AppKit's own
/// answer. Replaced once per process, as ``RemoteLayerCursorCapture`` replaces `NSCursor.set()`. The window keeps its
/// class: giving it a subclass made at run time broke AppKit's own key-value observing of its windows, which is
/// registered by class (2026-12-17: `NSRangeException` when such a panel was freed).
@MainActor
enum RemoteLayerOverlayKeying {
    /// The overlay window that has the pane's keyboard now.
    static weak var key: NSWindow?
    /// The pane has cmux's keyboard in an active cmux.
    static var hostKey = false

    /// Whether `window` reads as key now.
    static func reads(_ window: NSWindow) -> Bool { hostKey && key === window }

    /// The replacement, made the first time it is read (a lazy `static let` runs once per process).
    private static let installed: Bool = {
        let selector = #selector(getter: NSWindow.isKeyWindow)
        guard let method = class_getInstanceMethod(NSWindow.self, selector) else { return false }
        typealias IsKey = @convention(c) (NSWindow, Selector) -> Bool
        let original = unsafeBitCast(method_getImplementation(method), to: IsKey.self)
        let block: @convention(block) (NSWindow) -> Bool = { window in
            if original(window, selector) { return true }
            guard Thread.isMainThread else { return false }
            // main-proof: checked on the line above (AppKit reads a window's key state on the main thread)
            return MainActor.assumeIsolated { RemoteLayerOverlayKeying.reads(window) }
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
        return true
    }()

    /// Replaces the method; once per process. False when AppKit has no such method to replace.
    @discardableResult
    static func install() -> Bool { installed }
}
