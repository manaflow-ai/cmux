public import AppKit

extension NSView {
    /// Whether a container's hold keeps this view on screen now: it is the view that the hold of a container above it
    /// keeps (``PanePaintHold/kept``, ``PaintHoldHosting``), or it lies inside that view.
    ///
    /// The window keeps the workspace it leaves until the next one drew, and a run of swaps hands that hold on. So the
    /// kept workspace is what the content area shows through the whole run, while the window's own content is
    /// already another workspace and the kept one is parked. A question about what is on screen that reads the
    /// window's content, or a tab's key, misses it; this one is asked of the view.
    ///
    /// One walk of the superviews. With no hold under way nothing else is read.
    public var isKeptOnScreenByPaintHold: Bool {
        sequence(first: self, next: { $0.superview }).dropFirst().contains { above in
            (above as? any PaintHoldHosting)?.paintHold.kept.map { isDescendant(of: $0) } ?? false
        }
    }
}
