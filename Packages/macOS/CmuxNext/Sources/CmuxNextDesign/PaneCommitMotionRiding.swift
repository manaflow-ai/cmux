public import AppKit

/// Lifecycle hooks for a view whose picture another process draws (such as a terminal whose program repaints at the new
/// grid) while its pane rides a split, close, zoom or unzoom move under Core Animation clipping.
///
/// Every in-window pane view rides **by default** unless it reports ``PaneContentOwnWindow/drawsInOwnWindow`` `true`
/// (an unhosted external child window) or has a degenerate area smaller than 1 pt (`< 1 pt` width or height). Views
/// conform to this protocol only when they need begin/end notifications (``paneCommitMotionDidBegin()``,
/// ``paneCommitMotionDidEnd()``). Each begin gets one end, in the frame that ends the motion; a second act begins only
/// the content it moves that had not begun yet.
@MainActor
public protocol PaneCommitMotionRiding: NSView {
    /// The move that begins in this frame is a zoom: the pane takes its whole screen. Called just before that move's
    /// ``paneCommitMotionDidBegin()``; a split, a close and an unzoom do not call it.
    func paneCommitMotionWillZoom()
    /// The pane's move begins in this frame: its new size shows from here, under the moving clip.
    func paneCommitMotionDidBegin()
    /// The motion ended (or a change showed in one frame): the pane is at rest.
    func paneCommitMotionDidEnd()
}

public extension PaneCommitMotionRiding {
    func paneCommitMotionWillZoom() {}
    func paneCommitMotionDidBegin() {}
    func paneCommitMotionDidEnd() {}
}

public extension NSView {
    /// The view of this pane content that rides its pane's move and hears its begin and end: the content itself, or the
    /// top view that shows in its content area and fills it (``paneCommitMotionTop``). Nil: no lifecycle hooks.
    /// O(the area's views), no layout.
    var paneCommitMotionRider: (any PaneCommitMotionRiding)? {
        (self as? any PaneCommitMotionRiding) ?? (paneCommitMotionTop as? any PaneCommitMotionRiding)
    }

    /// Diagnostic reason this pane content opts out of commit-motion riding, or `nil` when it rides.
    ///
    /// Riding is default-on for all in-window views with non-degenerate (`>= 1 x 1 pt`) area. Only unhosted own-window
    /// content (``PaneContentOwnWindow/drawsInOwnWindow``) or degenerate `< 1 pt` areas opt out so silent 1-frame snaps
    /// cannot sneak in unnoticed. O(the area's views), no layout.
    var paneCommitMotionOptOutReason: String? {
        guard let area = paneCommitMotionArea else {
            guard bounds.width >= 1, bounds.height >= 1 else {
                return "\(type(of: self)) (degenerate area \(Int(bounds.width))x\(Int(bounds.height)))"
            }
            return drawsInOwnWindowNow ? "\(type(of: self)) (draws in own window)" : nil
        }
        guard area.bounds.width >= 1, area.bounds.height >= 1 else {
            return "\(type(of: area)) (degenerate area \(Int(area.bounds.width))x\(Int(area.bounds.height)))"
        }
        if let top = paneCommitMotionTop {
            return top.drawsInOwnWindowNow ? "\(type(of: top)) (draws in own window)" : nil
        }
        return area.drawsInOwnWindowNow ? "\(type(of: area)) (draws in own window)" : nil
    }

    /// Whether this pane content rides its pane's move now (default-on unless ``paneCommitMotionOptOutReason`` is non-nil).
    var paneRidesCommitMotion: Bool {
        paneCommitMotionOptOutReason == nil
    }

    /// Whether this view, or a shown direct subview of it, draws in a window of its own now (``PaneContentOwnWindow``).
    /// O(its subviews), no layout.
    private var drawsInOwnWindowNow: Bool {
        if let own = self as? any PaneContentOwnWindow, own.drawsInOwnWindow { return true }
        return subviews.contains { !$0.isHidden && ($0 as? any PaneContentOwnWindow)?.drawsInOwnWindow == true }
    }

    /// This pane content's area: the view itself, or its first direct subview that is one.
    internal var paneCommitMotionArea: PaneContentAreaView? {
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
