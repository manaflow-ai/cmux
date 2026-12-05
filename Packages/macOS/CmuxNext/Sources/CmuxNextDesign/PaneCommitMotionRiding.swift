public import AppKit

/// A view that can ride its pane's move at a split, a close or a zoom: it has its final size and place in the frame
/// that shows the change, and while the pane's clip moves over it for a tenth of a second it shows no cut and no
/// stretched frame. A terminal's host is one: its surface is drawn at the new size for that frame.
///
/// Most kinds state only the marker. A kind with no marker does not ride: a change that would move its pane shows in
/// one frame, as it does with the pane animations off.
///
/// A kind whose picture another process draws (a terminal: its program repaints at the new grid) hears when its pane's
/// move begins and when it ends (``paneCommitMotionDidBegin()``, ``paneCommitMotionDidEnd()``). A terminal sends its
/// program the new size at the begin, and keeps its last whole picture until the program draws one at that size or
/// the motion ends, whichever comes first; a program slower than the motion shows its own screen at the end. Each
/// begin gets one end, in the frame that ends the motion; a second act begins only the content it moves that had not
/// begun yet.
@MainActor
public protocol PaneCommitMotionRiding: NSView {
    /// The pane's move begins in this frame: its new size shows from here, under the moving clip.
    func paneCommitMotionDidBegin()
    /// The motion ended (or a change showed in one frame): the pane is at rest.
    func paneCommitMotionDidEnd()
    /// Before each act that moves the pane, also one that comes while it rides: whether the content keeps its last
    /// whole picture to the motion's end (`true`: a zoom or an unzoom, whose one pane covers the others) or shows its
    /// new picture at once (`false`: a split or a close, whose panes only uncover what they show at their new size).
    func paneCommitMotionKeepsLastPicture(_ keeps: Bool)
}

public extension PaneCommitMotionRiding {
    func paneCommitMotionDidBegin() {}
    func paneCommitMotionDidEnd() {}
    func paneCommitMotionKeepsLastPicture(_ keeps: Bool) {}
}

public extension NSView {
    /// The view of this pane content that rides its pane's move and hears its begin and end: the content itself, or the
    /// top view that shows in its content area and fills it (``paneCommitMotionTop``). Nil: nothing rides. O(the area's
    /// views), no layout.
    var paneCommitMotionRider: (any PaneCommitMotionRiding)? {
        (self as? any PaneCommitMotionRiding) ?? (paneCommitMotionTop as? any PaneCommitMotionRiding)
    }

    /// Whether this pane content rides its pane's move now: the top view that shows in its content area and fills it
    /// is a ``PaneCommitMotionRiding`` view, or the content has no area and is one itself. Views under the top one
    /// are covered, and a hidden view (a parked tab) shows nothing. An area with another kind on top does not ride,
    /// whatever its container is: what the area shows is what the moving clip would cut.
    ///
    /// An area that shows no view yet and waits for a terminal that comes next (``PaneContentAreaView/waitsForContent``
    /// or its ``PaneContentAreaView/waitingGround``: a split's new pane in its key's frame) rides: a flat ground, or the
    /// window's own see-through ground, has nothing to cut, and the terminal's host comes into it at its final size.
    /// O(the area's views), no layout.
    ///
    /// A riding view that shows content drawn in a window of its own (``PaneContentOwnWindow``: itself or a direct
    /// subview, a cmux page on the Chromium engine) does not ride: the move's clip does not cut that window.
    var paneRidesCommitMotion: Bool {
        guard let area = paneCommitMotionArea else { return self is any PaneCommitMotionRiding && !drawsInOwnWindowNow }
        guard area.bounds.width >= 1, area.bounds.height >= 1 else { return false }
        guard let top = paneCommitMotionTop else { return area.waitsForContent || area.waitingGround != nil }
        return top is any PaneCommitMotionRiding && !top.drawsInOwnWindowNow
    }

    /// Whether this view, or a shown direct subview of it, draws in a window of its own now (``PaneContentOwnWindow``).
    /// O(its subviews), no layout.
    private var drawsInOwnWindowNow: Bool {
        if let own = self as? any PaneContentOwnWindow, own.drawsInOwnWindow { return true }
        return subviews.contains { !$0.isHidden && ($0 as? any PaneContentOwnWindow)?.drawsInOwnWindow == true }
    }

    /// This pane content's area: the view itself, or its first direct subview that is one.
    private var paneCommitMotionArea: PaneContentAreaView? {
        if let area = self as? PaneContentAreaView { return area }
        return subviews.lazy.compactMap { $0 as? PaneContentAreaView }.first
    }

    /// The top view that shows in this pane content's area and fills it; nil: the area shows no such view, or the
    /// content has no area.
    var paneCommitMotionTop: NSView? {
        guard let area = paneCommitMotionArea else { return nil }
        let room = area.bounds.insetBy(dx: 0.5, dy: 0.5)
        return area.subviews.last { !$0.isHidden && $0.alphaValue > 0 && $0.frame.contains(room) }
    }
}
