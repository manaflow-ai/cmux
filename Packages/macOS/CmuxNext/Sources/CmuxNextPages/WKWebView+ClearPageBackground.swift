import CmuxNextCompat
import CmuxNextWakeups
public import WebKit

extension WKWebView {
    /// Makes the view transparent: WebKit's opaque backing would hide the window's backdrop.
    /// macOS has no public switch, so this uses `_setDrawsBackground:` through checked KVC.
    func clearPageBackground() {
        CheckedKVC.set("drawsBackground", to: false, on: self)
        underPageBackgroundColor = .clear
    }

    /// Re-applies clear backing and requests a redraw after element fullscreen ends, so WebKit
    /// never leaves a transparent page stuck opaque black until a scroll forces a repaint.
    func restoreClearPageBackgroundAfterFullscreen() {
        clearPageBackground()
        layer?.backgroundColor = nil
        needsDisplay = true
        layer?.setNeedsDisplay()
    }

    /// Watches `fullscreenState` and restores clear backing whenever element fullscreen exits.
    func observeFullscreenExitToKeepClearBackground() -> NSKeyValueObservation {
        observe(\.fullscreenState, options: [.old, .new]) { @Sendable [weak self] _, change in
            guard change.newValue == .notInFullscreen,
                  let previous = change.oldValue, previous != .notInFullscreen else { return }
            MainDelivery().run { self?.restoreClearPageBackgroundAfterFullscreen() }
        }
    }
}
