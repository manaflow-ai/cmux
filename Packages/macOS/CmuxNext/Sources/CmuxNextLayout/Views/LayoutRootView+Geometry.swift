public import AppKit

/// The layout's geometry queries: where a split goes, the panes' frames for directional focus, a pane's resting width
/// (moved out of `LayoutRootView.swift`, past its line budget).
extension LayoutRootView {
    /// Where a split of `pane` along `axis` would go given the current
    /// viewport (`SplitRoom`). `removing` is a pane that disappears in the
    /// same step (a moved tab's source pane when it was its only tab).
    /// Returns `.split` for a pane this view does not show or has not measured.
    public func splitPlacement(splitting pane: PaneID, axis: SplitAxis, removing: PaneID? = nil) -> SplitPlacement {
        guard let screen = model.screen(containing: pane), let view = screenViews[screen.id] else { return .split }
        return view.splitPlacement(splitting: pane, axis: axis, removing: removing)
    }

    /// Pane frames of the active screen for directional focus: docked
    /// columns placed before and after the strip (one logical line).
    public var navigationFrames: [PaneID: CGRect] {
        guard let active = model.activeScreenID, let view = screenViews[active] else { return [:] }
        return view.navigationFrames
    }

    /// ``navigationFrames`` of the screen that holds `pane`, active or not: a hidden screen view keeps
    /// its geometry at the root's size, so what opens beside a pane on a screen the person switched
    /// away from reads that screen's layout (RightColumn).
    public func navigationFrames(ofScreenContaining pane: PaneID) -> [PaneID: CGRect] {
        guard let screen = model.screen(containing: pane), let view = screenViews[screen.id] else { return [:] }
        return view.navigationFrames
    }

    /// The width `pane`'s content rests at in the layout this view shows: its frame in the geometry its
    /// screen's springs head for (the same geometry ``navigationFrames(ofScreenContaining:)`` reads),
    /// less the pane padding. A split's or a close's panes read their final widths from the turn the
    /// layout changes, not what a running spring shows: the source of a split keeps its old width until
    /// the spring lands, and the new pane starts as a zero-width sliver (review of #29787 at 29861047).
    /// No layout pass: the geometry is computed when the layout syncs. Nil for a pane no screen view
    /// lays out, or one not sized yet.
    public func restingContentWidth(of pane: PaneID) -> CGFloat? {
        guard let screen = model.screen(containing: pane), let view = screenViews[screen.id], view.bounds.width > 0,
              let cell = view.baseGeometry.panes[pane] else { return nil }
        let width = PaneChromeGeometry.contentRect(forCell: CGRect(origin: .zero, size: cell.size), style: context.style).width
        return width > 0 ? width : nil
    }
}
