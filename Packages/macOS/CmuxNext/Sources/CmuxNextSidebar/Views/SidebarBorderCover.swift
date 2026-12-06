public import AppKit

/// What the sidebar's border covers of the pane beside it. The border at rest (`sidebar.border`) is centered on the
/// sidebar's edge (``SidebarResizeHandle``), so half of it lies over the pane beside a left sidebar.
@MainActor public struct SidebarBorderCover {
    public init() {}
    /// How much of the leading edge of `row` (a pane's tab row, in the window's coordinates) the border of `sidebar`
    /// covers. 0 with no border at rest, beside no pane's edge, and where the line does not run.
    public static func cover(of sidebar: SidebarContainerView, leadingEdgeOf row: CGRect) -> CGFloat {
        let handle = sidebar.handle
        guard handle.restingLineWidth > 0, !handle.isHiddenOrHasHiddenAncestor, !sidebar.isHidden, handle.window != nil else { return 0 }
        let line = handle.convert(handle.drawnLineFrame, to: nil)
        guard line.minX <= row.minX, row.minX < line.maxX, line.minY < row.maxY, row.minY < line.maxY else { return 0 }
        return line.maxX - row.minX
    }
}
