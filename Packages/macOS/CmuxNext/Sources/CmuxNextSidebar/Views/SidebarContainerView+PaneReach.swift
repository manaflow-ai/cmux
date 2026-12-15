public import AppKit
import CmuxNextDesign

// The card's gutter is shared with the sidebar surface. The sidebar owns the part of that
// gutter which follows its rows, leaving the one named row-to-card gap before the card itself.
// Keeping this geometry here means the standard sidebar and its hover-card column use the same edge.
extension SidebarContainerView {
    /// The amount of the curved pane gutter the standard sidebar surface reaches into.
    ///
    /// A row ends `SidebarStyle.rowEdgeGap` before the surface edge. The remaining distance to the
    /// card is the scaled `SidebarStyle.rowToPaneGap`. Flat styles have no pane gutter and retain
    /// their existing width and edge.
    public static var paneReach: CGFloat {
        guard Metrics.cardEdgeIsSidebarSeam else { return 0 }
        let gutter = CornerFlush.current.sidebarGap ?? Metrics.mainPaneGutter
        return max(0, gutter + SidebarStyle.rowEdgeGap - SidebarStyle.rowToPaneGap)
    }

    /// Rail content is an overlay and does not take space from the pane.
    /// The float is a card of its own, inset from the window edges: it reaches no gutter either.
    public var paneReach: CGFloat { model.style == .rail || isFloatOverlay || model.isFloating ? 0 : Self.paneReach }

    /// Keeps the curved-card edge line in the titlebar band, above the card: the row-to-card gap
    /// stays plain sidebar background, and flat styles keep the full-height line. A shaded chrome
    /// (`appearance.sidebarSurface` separate, as in Two-Tone) keeps it full height too: the card's
    /// edge on a faint shade does not read as the seam (Leo 2026-11-12: "in two-tone mode, it, like,
    /// the one between the sidebar and the transcript disappears"). `rootY` is in the container's
    /// superview coordinates, which is also where the main-pane card frame is reported.
    public func updateResizeLine(cardMaxY rootY: CGFloat) {
        handle.refreshStyle()
        // Full height unless the card's edge is the seam (``Metrics/cardEdgeIsSidebarSeam``: the default folder tab
        // keeps the line) and the chrome is unshaded (#41935: a separate sidebar surface keeps it too).
        // Debug `sidebar.cornerMorph`: the tint parts sidebar and content, and the line would cut the joins.
        guard !cornerMorphHidesLine else {
            handle.lineMinY = .greatestFiniteMagnitude
            return
        }
        guard Metrics.cardEdgeIsSidebarSeam, DesignSettings.shared.sidebarSurface != .separate else {
            handle.lineMinY = 0
            return
        }
        guard let root = superview else { return }
        handle.lineMinY = handle.convert(CGPoint(x: 0, y: rootY), from: root).y
    }

    /// The sidebar's on-screen share of its width, 0 to 1: its animated width over the user's width
    /// (the window's toolbar band opens in step with it, cx-uxdr). Read from the width constraint,
    /// which the slide sets each frame and a resize drag sets to the dragged width, not from the
    /// laid-out frame: Auto Layout rounds the frame to whole pixels, so a drag's fractional width
    /// read the share just under 1 and moved the band's toggle, Back and Forward by a pixel (#48495).
    public var onScreenShare: CGFloat {
        let width = model.width
        guard width > 0 else { return model.isHidden ? 0 : 1 }
        return min(1, max(0, widthConstraint.constant / width))
    }

    /// The container's frame in `view`'s coordinates (the window's for nil), widened by the visible
    /// pane reach on the edge that faces the content.
    public func visualFrame(in view: NSView?) -> CGRect {
        var rect = convert(bounds, to: view)
        let reach = visualPaneReach
        guard reach > 0 else { return rect }
        if side == .right { rect.origin.x -= reach }
        rect.size.width += reach
        return rect
    }

    /// The sidebar's rect for the window's overlay occluder (window coordinates, the visible pane
    /// reach included), so pages and pane overlays stay under the whole surface; nil while it is
    /// collapsed or hidden.
    public var occluderRectInWindow: CGRect? {
        frame.width > 0.5 && !isHidden ? visualFrame(in: nil) : nil
    }

    /// Routes the root view's hit test into the pane reach. `hit` is the root's own result for
    /// `point` (in `root`'s coordinates, this container's superview). Root siblings such as the
    /// resize handle keep their z-order: only a point the root itself took (`hit === root`) in the
    /// visible reach band beyond this container's frame goes to the sidebar's extended panel.
    public func routePaneReach(_ hit: NSView?, at point: NSPoint, in root: NSView) -> NSView? {
        guard hit === root, !isHidden, visualPaneReach > 0, visualFrame(in: root).contains(point),
              !convert(bounds, to: root).contains(point) else { return hit }
        return hitTest(point) ?? hit
    }

    /// Expands the clip into the pane gutter while the panel is shown. When the panel collapses,
    /// the clip gives that reach back so no sliver of a row remains visible at width zero.
    /// `animated`: the clip's edge rides the width motion's progress (`startWidthMotion`), else it lands now.
    func setClipReach(_ reach: CGFloat, collapsed: Bool, animated: Bool) {
        let (edge, target) = clipReachEdge(reach, collapsed: collapsed)
        guard !animated else { return }
        edge.constant = target
        // A slide under way rides the edge on screen now (a side or style switch moved it, or the reach changed):
        // its next frames write this edge at this reach, never the one it started on.
        if widthLeg != nil { widthLeg?.reach = (target, target); widthLeg?.edge = edge }
    }

    /// The clip constraint that reaches into the gutter on this side, and its constant for `reach`; the other edge's
    /// constant is reset here.
    func clipReachEdge(_ reach: CGFloat, collapsed: Bool) -> (edge: NSLayoutConstraint, target: CGFloat) {
        let amount = collapsed ? 0 : reach
        let (edge, other) = side == .left ? (clipTrailing, clipLeading) : (clipLeading, clipTrailing)
        other.constant = 0
        return (edge, amount * (side == .left ? 1 : -1))
    }
}
