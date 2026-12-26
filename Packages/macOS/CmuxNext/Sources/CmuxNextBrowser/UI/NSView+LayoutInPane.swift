import AppKit

extension NSView {
    /// Lays out now, so no frame shows an empty toolbar, but only in a pane that has its size. In one still 0 high the
    /// page area solved to 0 and the toolbar to the bottom, and both stayed there: the view already had its own size, so
    /// placing the pane laid out nothing. There it lays out in the window's next pass instead.
    func layoutOnceItsPaneHasASize() {
        if let pane = superview?.bounds.size, pane.width >= 1, pane.height >= 1 {
            layoutSubtreeIfNeeded()
        } else {
            needsLayout = true
        }
    }
}
