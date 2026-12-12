public import AppKit
import CmuxNextDesign

/// What the sidebar's border covers of the pane beside it. The border at rest (`sidebar.border`) is centered on the
/// sidebar's edge (``SidebarResizeHandle``), so half of it lies over the adjacent pane.
@MainActor public struct SidebarBorderCover {
    public init() {}

    private static func lineInWindow(of sidebar: SidebarContainerView) -> CGRect? {
        let handle = sidebar.handle
        let borderWidth = Metrics.sidebarBorderWidth
        guard borderWidth > 0, !CornerFlush.isShellActive, sidebar.model.style != .rail, !sidebar.isFloatOverlay,
              !handle.isHiddenOrHasHiddenAncestor, !sidebar.isHidden, handle.window != nil else { return nil }
        let frame = handle.resolvedLineFrame(restingWidth: borderWidth)
        guard !frame.isEmpty else { return nil }
        return handle.convert(frame, to: nil)
    }

    /// How much of the leading edge of `row` (a pane's tab row, in the window's coordinates) the border of `sidebar`
    /// covers. 0 with no border at rest, beside no pane's edge, and where the line does not run.
    public static func cover(of sidebar: SidebarContainerView, leadingEdgeOf row: CGRect) -> CGFloat {
        guard let line = lineInWindow(of: sidebar),
              line.minX <= row.minX, row.minX < line.maxX, line.minY < row.maxY, row.minY < line.maxY
        else { return 0 }
        return line.maxX - row.minX
    }

    /// How much of the trailing edge of `row` (in window coordinates) a right-side sidebar's border covers.
    public static func trailingCover(of sidebar: SidebarContainerView, trailingEdgeOf row: CGRect) -> CGFloat {
        guard let line = lineInWindow(of: sidebar),
              line.minX < row.maxX, row.maxX <= line.maxX, line.minY < row.maxY, row.minY < line.maxY
        else { return 0 }
        return row.maxX - line.minX
    }
}
