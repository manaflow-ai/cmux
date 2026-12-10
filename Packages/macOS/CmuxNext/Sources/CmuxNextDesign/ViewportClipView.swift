public import AppKit

/// A clip view that says each time what it shows moves or resizes: a wheel, a scroller drag, `scroll(to:)`,
/// `scrollToVisible`, `reflectScrolledClipView`, a resize, a new bounds size (a magnification). A list that draws only the rows in view (the visible-rows
/// contract) mounts its rows from ``viewportDidChange()``.
///
/// A move is heard in `scroll(to:)` as well as `setBoundsOrigin(_:)`: AppKit's own scrolls move the bounds without
/// calling `setBoundsOrigin(_:)`. Measured on macOS 27.0.1 (2026-12-05): `scroll(to:)` to 500,
/// `scrollToVisible` and `NSView.scroll(_:)` each moved the clip through `scroll(to:)`, and none called
/// `setBoundsOrigin(_:)`. The lists that listened there alone kept the rows of where they had been: the notifications
/// panel, the popups, the sidebar's bands, the Mac screen's rows and the chat's session info.
@MainActor
open class ViewportClipView: NSClipView {
    /// Runs after each move or resize.
    public var onViewportChange: (() -> Void)?
    /// Inside `scroll(to:)`: a `setBoundsOrigin(_:)` it makes (older macOS) is the same move, told once at its end.
    private var scrolling = false

    override open func scroll(to newOrigin: NSPoint) {
        let outer = !scrolling
        scrolling = true
        super.scroll(to: newOrigin)
        if outer {
            scrolling = false
            viewportDidChange()
        }
    }

    override open func setBoundsOrigin(_ newOrigin: NSPoint) {
        super.setBoundsOrigin(newOrigin)
        if !scrolling { viewportDidChange() }
    }

    /// A layout pass sets the same size again: only a new size is told, so a list does not refill on every pass.
    override open func setFrameSize(_ newSize: NSSize) {
        let old = frame.size
        super.setFrameSize(newSize)
        if frame.size != old { viewportDidChange() }
    }

    override open func setBoundsSize(_ newSize: NSSize) {
        let old = bounds.size
        super.setBoundsSize(newSize)
        if bounds.size != old { viewportDidChange() }
    }

    /// What the clip shows moved or resized. An override calls super.
    open func viewportDidChange() { onViewportChange?() }
}
