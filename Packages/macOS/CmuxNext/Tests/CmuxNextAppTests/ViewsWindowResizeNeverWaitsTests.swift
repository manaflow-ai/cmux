import AppKit
@testable import CmuxNextApp
import CmuxNextTestSupport
import Testing

/// Views window mode (a prototype): the fork's Views bridge on the cmux window asks it, through the Objective-C runtime as
/// it asks a `CefNSWindow` (fork API 27, `-cmuxEmbedderResizeTimeout`), how long a resize of the window may hold the
/// window's Core Animation commit for the page compositor's frame at the new size. A window that does not answer gets
/// Chromium's own `kUIPaintTimeout` (500 ms): each window resize step over a page with no frame at the new size held the
/// commit for up to half a second. The user's rule (2026-11-28): resizing is never blocked by waiting for something, for
/// any reason. With 0 Chromium never synchronizes the commit (`NativeWidgetNSWindowBridge::UpdateWindowGeometry`) and
/// its pre-commit wait has no time (`PreCommitTimeout`).
@MainActor @Suite(.serialized, .closesItsWindows) struct ViewsWindowResizeNeverWaitsTests {
    @Test func theViewsBridgeIsToldAWindowResizeNeverWaitsForAPage() {
        _ = NSApplication.shared
        let window = ShellWindow(contentRect: CGRect(x: -4000, y: -4000, width: 400, height: 300),
                                 styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        // The fork's read (cmux_embedder_resize_sync.patch, CmuxEmbedderResizeTimeout): respondsToSelector:, then the
        // method's implementation called as a C function returning a double.
        let selector = NSSelectorFromString("cmuxEmbedderResizeTimeout")
        #expect(window.responds(to: selector),
                "the cmux window does not answer the fork's resize timeout, so Chromium holds each resize up to 500 ms")
        guard window.responds(to: selector) else { return }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Double
        let timeout = unsafeBitCast(window.method(for: selector), to: Getter.self)(window, selector)
        #expect(timeout == 0, "a window resize may hold the window's commit \(timeout) s for a page's frame")
    }
}
