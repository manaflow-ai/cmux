/// Which panes touch the screen's trailing (right) edge, read from the split tree: only their tab rows keep the window
/// a drag room past + in the top row (`TabStripView.titlebarTrailingRoom`, #73016). Leo 2026-12-09, on the gap between
/// + and the top right buttons: "i think we can just only do that for the rightmost pane".
extension SplitNode {
    /// The leaves whose right edge is the tree's: a side-by-side split's right child's, both children of a stacked one.
    public var trailingEdgePanes: Set<PaneID> {
        switch self {
        case let .leaf(pane): [pane]
        case let .split(_, axis, _, a, b): axis == .horizontal ? b.trailingEdgePanes : a.trailingEdgePanes.union(b.trailingEdgePanes)
        }
    }
}

extension ScreenLayout {
    /// The panes that touch the screen's right edge. A zoom shows one leaf, which does. In columns: the right dock, else the
    /// last scrolling column (the strip's end; a column scrolled past the viewport's right edge is not told apart), and
    /// the top and bottom docks, which span the screen.
    public var trailingEdgePanes: Set<PaneID> {
        switch self {
        case let .splits(root): return root.trailingEdgePanes
        case let .columns(columns):
            let docks = DockStripGeometry.docks(columns)
            let spans = [docks.top, docks.bottom, docks.right ?? docks.scrolling.last ?? docks.left].compactMap { $0 }
            return spans.reduce(into: Set<PaneID>()) { $0.formUnion($1.root.trailingEdgePanes) }
        }
    }
}
