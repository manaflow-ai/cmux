public import AppKit

extension LayoutRootView {
    /// The pane showing under `point` (this view's coordinates) on the active screen, and the part
    /// of its frame that shows: a docked column's pane over the strip, a strip pane clipped off the
    /// docks and the view's edges. Nil outside the view or between panes (a pane drag, cx-8bv1j).
    public func visiblePane(at point: CGPoint) -> (pane: PaneID, frame: CGRect)? {
        guard bounds.contains(point), let active = model.activeScreenID, let view = screenViews[active], !view.isHidden else { return nil }
        // `convert`, not the frame offset: a canvas screen's bounds are its camera.
        let local = view.convert(point, from: self)
        guard let pane = view.pane(at: local), var frame = view.displayedFrame(of: pane) else { return nil }
        if view.geometry.scrolls(pane: pane) { frame = frame.intersection(view.uncoveredRect) }
        frame = frame.intersection(view.bounds)
        guard !frame.isNull, frame.contains(local) else { return nil }
        return (pane, convert(frame, from: view))
    }

    /// Displayed frame of `pane` in this view's coordinates (active screen only).
    public func frame(of pane: PaneID) -> CGRect? {
        guard let active = model.activeScreenID, let view = screenViews[active], let rect = view.displayedFrame(of: pane) else { return nil }
        return convert(rect, from: view)
    }
    /// The width of `pane` that the last frame showed on the active screen: its host's presentation (with the moves of a
    /// motion on it) inside the screen; 0 while the host is hidden (a new pane before it has room). A bench reads it on
    /// each frame tick: the model's frame of a new pane is whole in the pass that shows it, its pixels are not. 0 too
    /// while its raw size is below zero (a rect's width would read it as positive) or a motion's gate hides it or its clip.
    public func shownWidth(of pane: PaneID) -> CGFloat {
        guard let active = model.activeScreenID, let view = screenViews[active], !view.isHidden, let host = context.hosts[pane],
              host.superview === view, !host.isHidden, let layer = host.layer.map({ $0.presentation() ?? $0 }), !layer.isHidden,
              layer.bounds.size.width > 0, layer.bounds.size.height > 0, layer.opacity >= 0.01,
              (host.clipView.layer.map { ($0.presentation() ?? $0).opacity } ?? 1) >= 0.01 else { return 0 }
        let shown = layer.frame.intersection(view.bounds)
        return shown.isNull ? 0 : shown.width
    }

    /// Pane bounds after a keyboard split, before the pane exists; nil when the preview cannot predict it.
    public func newSplitPaneSize(splitting pane: PaneID, zone: PaneDropZone) -> CGSize? {
        guard let active = model.activeScreenID, let view = screenViews[active] else { return nil }
        return view.newSplitPaneSize(splitting: pane, zone: zone)
    }

    /// Pane content size after inserting a new pane at an existing divider, before the daemon reply.
    public func newDividerPaneSize(splitting split: SplitID, ratio: Double) -> CGSize? {
        guard let active = model.activeScreenID, let view = screenViews[active] else { return nil }
        return view.newDividerPaneSize(splitting: split, ratio: ratio)
    }

}
