public import CmuxNextDaemon
public import CmuxNextDesign
public import CmuxNextLayout
import CmuxNextTabs
public import CoreGraphics

/// Pure target-geometry to terminal grid projection helpers shared by windowed spawn sites.
public struct TargetTerminalSizing {
    public init() {}
    public typealias GridEstimator = (_ hostSize: CGSize, _ scale: CGFloat) -> CellSize?

    public static func solver(
        windowBounds: CGRect,
        windowScale: CGFloat?,
        docks: WindowDocks,
        dockGap: CGFloat,
        screenCount: Int,
        style: LayoutStyle
    ) -> PaneTargetGeometry? {
        guard windowBounds.width >= 1, windowBounds.height >= 1 else { return nil }
        return PaneTargetGeometry(
            windowContentBounds: windowBounds,
            windowScale: PaneTargetGeometry.resolvedScale(windowScale: windowScale),
            docks: docks,
            dockGap: dockGap,
            screenCount: max(1, screenCount),
            screenBarHeight: TabStripView.preferredHeight,
            style: style,
            chromeMetrics: .current
        )
    }

    public static func singlePaneContentSize(solver: PaneTargetGeometry?) -> CGSize? {
        guard let solver else { return nil }
        let chrome = PaneTargetGeometry.PaneChrome.terminal(barOnBottom: DesignSettings.shared.tabBarPosition == .bottom)
        let size = solver.singlePaneRects(chrome: chrome).contentHost.size
        return size.width >= 1 && size.height >= 1 ? size : nil
    }

    public static func singlePaneCellSize(
        solver: PaneTargetGeometry?,
        screenCount: Int = 1,
        workspaceID: String? = nil,
        estimate: GridEstimator
    ) -> CellSize? {
        guard var solver else { return nil }
        solver.screenCount = max(1, screenCount)
        let chrome = PaneTargetGeometry.PaneChrome.terminal(barOnBottom: DesignSettings.shared.tabBarPosition == .bottom)
        let rects = solver.singlePaneRects(workspaceID: workspaceID, chrome: chrome)
        return estimate(rects.contentHost.size, rects.scale)
    }

    public static func splitCellSize(
        solver: PaneTargetGeometry?,
        splitting pane: LayoutPaneID,
        in layout: ScreenLayout,
        axis: SplitAxis,
        ratio: Double = 0.5,
        insertFirst: Bool = false,
        evenSizing: Bool,
        workspaceID: String?,
        chrome: PaneTargetGeometry.PaneChrome,
        estimate: GridEstimator
    ) -> CellSize? {
        guard let solver, let rects = solver.projectedSplitRects(
            splitting: pane, in: layout, axis: axis, ratio: ratio,
            insertFirst: insertFirst, evenSizing: evenSizing, workspaceID: workspaceID, chrome: chrome
        ) else { return nil }
        return estimate(rects.contentHost.size, rects.scale)
    }

    public static func newColumnCellSize(
        solver: PaneTargetGeometry?,
        in layout: ScreenLayout,
        after pane: LayoutPaneID,
        left: Bool = false,
        width: Double,
        dock: DockColumn? = nil,
        workspaceID: String?,
        estimate: GridEstimator
    ) -> CellSize? {
        guard let solver else { return nil }
        let chrome = PaneTargetGeometry.PaneChrome.terminal(barOnBottom: DesignSettings.shared.tabBarPosition == .bottom)
        let rects = solver.projectedNewColumnRects(
            in: layout, after: pane, left: left, width: width, dock: dock, workspaceID: workspaceID, chrome: chrome
        )
        return estimate(rects.contentHost.size, rects.scale)
    }

    public static func newRowCellSize(
        solver: PaneTargetGeometry?,
        below pane: LayoutPaneID,
        in layout: ScreenLayout,
        heightPermille: Int? = nil,
        workspaceID: String?,
        estimate: GridEstimator
    ) -> CellSize? {
        guard let solver else { return nil }
        let chrome = PaneTargetGeometry.PaneChrome.terminal(barOnBottom: DesignSettings.shared.tabBarPosition == .bottom)
        guard let rects = solver.projectedNewRowRects(
            below: pane, in: layout, heightPermille: heightPermille, workspaceID: workspaceID, chrome: chrome
        ) else { return nil }
        return estimate(rects.contentHost.size, rects.scale)
    }
}
