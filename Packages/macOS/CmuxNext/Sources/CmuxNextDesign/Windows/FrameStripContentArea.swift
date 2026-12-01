public import AppKit

/// A view inside a pane's content host whose part of it a frame strip judges for blank frames instead of the whole host.
/// A browser's toolbar sits in its pane's content host and keeps its ink while the page under it goes blank, so the
/// whole host never reads as flat: a zoom that blanked a covered browser page (cmux#58266) measured 0 blank frames.
@MainActor
public protocol FrameStripContentArea: NSView {
    /// The part of this view that shows the content (a browser's page area, under its toolbar).
    var frameStripContentArea: NSView { get }
}

extension NSView {
    /// The view a frame strip judges for this pane content host: its first shown ``FrameStripContentArea``'s area,
    /// else the host itself. Depth first, at most `budget` views read (a pane's view tree is small).
    @MainActor public func frameStripJudgedArea(budget: Int = 256) -> NSView {
        var queue: [NSView] = [self], read = 0
        while let view = queue.popLast(), read < budget {
            read += 1
            if let area = view as? any FrameStripContentArea, !view.isHiddenOrHasHiddenAncestor {
                let judged = area.frameStripContentArea
                return judged.isDescendant(of: self) && !judged.isHiddenOrHasHiddenAncestor ? judged : self
            }
            queue.append(contentsOf: view.subviews.reversed())
        }
        return self
    }
}
