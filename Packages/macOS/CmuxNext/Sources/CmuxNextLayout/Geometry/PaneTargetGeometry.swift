public import CmuxNextDesign
public import CoreGraphics

/// Pure target geometry solver from a window's content area down to a pane's `contentHost` rect,
/// parameterized by explicit target `windowScale` (never reading `NSScreen.main`).
///
/// Used by pane layout, parked-frame calculation, terminal spawn sizing (`SpawnOptions.size`),
/// browser creation sizing, and New Tab spare pool sizing so every path computes the exact same
/// target frame before the view is revealed or spawned.
public nonisolated struct PaneTargetGeometry: Hashable, Sendable {
    /// Target chrome configuration for a pane's content host.
    public struct PaneChrome: Hashable, Sendable {
        /// Horizontal tab strip is hidden (e.g. lone tab hidden, pinned dock lone tab, or vertical tabs active).
        public var hidesStrip: Bool
        /// Horizontal tab strip sits on the bottom edge (`tabs.barPosition == .bottom`).
        public var barOnBottom: Bool
        /// Reserved leading width of the vertical tab list (0 when off; collapsed or expanded resting width when on).
        public var verticalTabWidth: CGFloat
        /// Content fills the pane under a browser header band or tab-row-sharing chat.
        public var fillsPane: Bool
        /// Explicit strip height override; nil resolves `chromeMetrics.resolvedStripHeight(scale:)`.
        public var stripHeightOverride: CGFloat?

        public init(
            hidesStrip: Bool = false,
            barOnBottom: Bool = false,
            verticalTabWidth: CGFloat = 0,
            fillsPane: Bool = false,
            stripHeightOverride: CGFloat? = nil
        ) {
            self.hidesStrip = hidesStrip
            self.barOnBottom = barOnBottom
            self.verticalTabWidth = max(0, verticalTabWidth)
            self.fillsPane = fillsPane
            self.stripHeightOverride = stripHeightOverride
        }

        /// Target chrome for a terminal tab (never shares the tab row or a browser header band).
        public static func terminal(
            hidesStrip: Bool = false,
            barOnBottom: Bool = false,
            verticalTabWidth: CGFloat = 0,
            stripHeightOverride: CGFloat? = nil
        ) -> PaneChrome {
            PaneChrome(
                hidesStrip: hidesStrip || verticalTabWidth > 0,
                barOnBottom: barOnBottom,
                verticalTabWidth: verticalTabWidth,
                fillsPane: false,
                stripHeightOverride: stripHeightOverride
            )
        }
    }

    /// Containment chain rects (y-down, whole/pixel-snapped points).
    public struct Rects: Hashable, Sendable {
        /// Workspace rect inside the window's content host (stage or docked workspace).
        public var workspace: CGRect
        /// Layout viewport inside `workspace` (origin `(0, 0)`, deducting `screenBarHeight` when >=2 screens).
        public var layout: CGRect
        /// Pane cell rect inside `layout`.
        public var cell: CGRect
        /// Padded pane rect inside `layout` (`PaneChromeGeometry.contentRect(forCell:style:)`).
        public var padded: CGRect
        /// Content host rect in pane-local coordinates (origin relative to `padded.origin`), deducting strip and vertical tabs.
        public var contentHost: CGRect
        /// Target display backing scale used for pixel alignment and chrome metrics.
        public var scale: CGFloat
    }

    public static let projectedPaneID = PaneID(rawValue: "__target-geometry-pane")
    public static let projectedSplitID = SplitID(rawValue: "__target-geometry-split")
    public static let projectedColumnID = ColumnID(rawValue: "__target-geometry-column")
    public static let projectedRowID = RowID(rawValue: "__target-geometry-row")

    /// Window content area rect (i.e. `WindowRootView.contentHost.bounds`).
    public var windowContentBounds: CGRect
    /// Explicit target window backing scale factor (never reads `NSScreen.main`).
    public var windowScale: CGFloat
    /// Docked workspaces within the window frame.
    public var docks: WindowDocks
    /// Gap between docked workspaces and the stage (`WindowFrameGeometry.gap`).
    public var dockGap: CGFloat
    /// Number of screens in the target workspace (>= 2 reserves `screenBarHeight` at the bottom).
    public var screenCount: Int
    /// Height of the bottom screen bar when `screenCount >= 2`.
    public var screenBarHeight: CGFloat
    /// Active layout style.
    public var style: LayoutStyle
    /// Pane chrome metrics for resolving tab strip height on `windowScale`.
    public var chromeMetrics: PaneChromeMetrics

    public init(
        windowContentBounds: CGRect,
        windowScale: CGFloat,
        docks: WindowDocks = WindowDocks(),
        dockGap: CGFloat = 0,
        screenCount: Int = 1,
        screenBarHeight: CGFloat = 0,
        style: LayoutStyle = LayoutStyle(),
        chromeMetrics: PaneChromeMetrics
    ) {
        self.windowContentBounds = windowContentBounds
        self.windowScale = Self.resolvedScale(windowScale: windowScale)
        self.docks = docks
        self.dockGap = max(0, dockGap)
        self.screenCount = max(1, screenCount)
        self.screenBarHeight = max(0, screenBarHeight)
        self.style = style
        self.chromeMetrics = chromeMetrics
    }

    /// Resolves explicit target scale without reading `NSScreen.main` when a window scale is supplied.
    public static func resolvedScale(windowScale: CGFloat?, fallback: CGFloat = 2) -> CGFloat {
        if let windowScale, windowScale > 0 { return windowScale }
        return fallback > 0 ? fallback : 2
    }

    /// Workspace rect inside `windowContentBounds` (docked workspace rect when docked, else stage rect).
    public func workspaceRect(for workspaceID: String? = nil) -> CGRect {
        let placement = WindowFrameGeometry(gap: dockGap).place(docks, in: windowContentBounds)
        if let workspaceID, let dockFrame = placement.frame(of: workspaceID) {
            return dockFrame
        }
        return placement.stage
    }

    /// Layout viewport rect inside `workspaceRect` (deducting `screenBarHeight` when `screenCount >= 2`).
    public func layoutRect(for workspaceRect: CGRect) -> CGRect {
        let barHeight = screenCount >= 2 ? screenBarHeight : 0
        return CGRect(x: 0, y: 0, width: max(0, workspaceRect.width), height: max(0, workspaceRect.height - barHeight))
    }

    /// Computes a pane's `contentHost` rect in pane-local coordinates (y-down, origin `(0, 0)`..`paneBounds.size`).
    public static func contentHostRect(
        in paneBounds: CGRect,
        chrome: PaneChrome,
        chromeMetrics: PaneChromeMetrics,
        scale: CGFloat
    ) -> CGRect {
        let effectiveScale = resolvedScale(windowScale: scale)
        let width = max(0, paneBounds.width)
        let height = max(0, paneBounds.height)
        let verticalWidth = min(max(0, chrome.verticalTabWidth), width)
        let strip: CGFloat
        if chrome.hidesStrip || verticalWidth > 0 {
            strip = 0
        } else if let override = chrome.stripHeightOverride {
            strip = max(0, override)
        } else {
            strip = chromeMetrics.resolvedStripHeight(scale: effectiveScale)
        }
        var host: CGRect
        if chrome.fillsPane {
            host = CGRect(x: 0, y: 0, width: width, height: height)
        } else {
            let contentHeight = max(0, height - strip)
            let y = chrome.barOnBottom ? 0 : min(strip, height)
            host = CGRect(x: 0, y: y, width: width, height: contentHeight)
        }
        if verticalWidth > 0 {
            host = CGRect(x: host.minX + verticalWidth, y: host.minY,
                          width: max(0, host.width - verticalWidth), height: host.height)
        }
        func snap(_ value: CGFloat) -> CGFloat { (value * effectiveScale).rounded() / effectiveScale }
        return CGRect(x: snap(host.minX), y: snap(host.minY), width: max(0, snap(host.width)), height: max(0, snap(host.height)))
    }

    /// Computes rects for a single-pane workspace (e.g. `Cmd+N` new workspace or new screen).
    public func singlePaneRects(workspaceID: String? = nil, chrome: PaneChrome = .terminal()) -> Rects {
        let layout = ScreenLayout.splits(.leaf(Self.projectedPaneID))
        let workspace = workspaceRect(for: workspaceID)
        let layoutViewport = layoutRect(for: workspace)
        let geometry = ScreenGeometry.compute(layout, viewport: layoutViewport.size, style: style, scale: windowScale)
        let cell = geometry.panes[Self.projectedPaneID] ?? layoutViewport
        return makeRects(workspace: workspace, layout: layoutViewport, cell: cell, chrome: chrome)
    }

    /// Computes rects for an existing `pane` in `layout`.
    public func rects(
        for pane: PaneID,
        in layout: ScreenLayout,
        workspaceID: String? = nil,
        chrome: PaneChrome = .terminal()
    ) -> Rects? {
        let workspace = workspaceRect(for: workspaceID)
        let layoutViewport = layoutRect(for: workspace)
        let geometry = ScreenGeometry.compute(layout, viewport: layoutViewport.size, style: style, scale: windowScale)
        guard let cell = geometry.panes[pane] else { return nil }
        return makeRects(workspace: workspace, layout: layoutViewport, cell: cell, chrome: chrome)
    }

    /// Computes projected rects for the newly created pane when splitting `pane` along `axis`.
    public func projectedSplitRects(
        splitting pane: PaneID,
        in layout: ScreenLayout,
        axis: SplitAxis,
        ratio: Double = 0.5,
        insertFirst: Bool = false,
        evenSizing: Bool = false,
        workspaceID: String? = nil,
        chrome: PaneChrome = .terminal()
    ) -> Rects? {
        let clampedRatio = min(max(ratio, SplitRatio.range.lowerBound), SplitRatio.range.upperBound)
        var splitChanges: [SplitRatioChange] = []

        func splitTree(_ root: SplitNode) -> SplitNode? {
            guard root.contains(pane) else { return nil }
            if evenSizing, abs(clampedRatio - 0.5) < 0.0001 {
                splitChanges = EvenSplitRatios.changes(splitting: pane, axis: axis, in: root)
            }
            return root.replacingLeaf(pane) { leaf in
                .split(
                    Self.projectedSplitID,
                    axis: axis,
                    ratio: clampedRatio,
                    a: insertFirst ? .leaf(Self.projectedPaneID) : leaf,
                    b: insertFirst ? leaf : .leaf(Self.projectedPaneID)
                )
            }
        }

        let projected: ScreenLayout
        switch layout {
        case let .splits(root):
            guard let next = splitTree(root) else { return nil }
            projected = .splits(next)
        case let .columns(columns):
            var updated = columns
            var found = false
            for index in updated.indices {
                if updated[index].hasRows {
                    for rowIndex in updated[index].rows.indices {
                        if let next = splitTree(updated[index].rows[rowIndex].root) {
                            updated[index].rows[rowIndex].root = next
                            found = true
                            break
                        }
                    }
                    if found { break }
                } else if let next = splitTree(updated[index].root) {
                    updated[index].root = next
                    found = true
                    break
                }
            }
            guard found else { return nil }
            projected = .columns(updated)
        }

        let settled = splitChanges.reduce(projected) { current, change in
            guard change.split != Self.projectedSplitID else { return current }
            let clamped = min(max(change.ratio, SplitRatio.range.lowerBound), SplitRatio.range.upperBound)
            return current.settingRatio(clamped, for: change.split)
        }
        return rects(for: Self.projectedPaneID, in: settled, workspaceID: workspaceID, chrome: chrome)
    }

    /// Computes projected rects for a newly inserted column in `layout` (scrolling strip or edge dock).
    public func projectedNewColumnRects(
        in layout: ScreenLayout,
        after pane: PaneID? = nil,
        left: Bool = false,
        width: Double = ColumnWidthPreset.defaultWidth,
        dock: DockColumn? = nil,
        workspaceID: String? = nil,
        chrome: PaneChrome = .terminal()
    ) -> Rects {
        let clampedWidth = min(max(width, ColumnWidthPreset.widthRange.lowerBound), ColumnWidthPreset.widthRange.upperBound)
        let newColumn = LayoutColumn(id: Self.projectedColumnID, width: clampedWidth, root: .leaf(Self.projectedPaneID), dock: dock)
        var columns: [LayoutColumn]
        switch layout {
        case let .splits(root):
            columns = [LayoutColumn(id: ColumnID(rawValue: "__existing-column"), width: 1.0, root: root)]
        case let .columns(existing):
            columns = existing
        }
        if let pane, let index = columns.firstIndex(where: { $0.root.contains(pane) || $0.rows.contains { $0.root.contains(pane) } }) {
            let insertionIndex = left ? index : min(index + 1, columns.count)
            columns.insert(newColumn, at: insertionIndex)
        } else {
            columns.append(newColumn)
        }
        let projected = ScreenLayout.columns(columns)
        return rects(for: Self.projectedPaneID, in: projected, workspaceID: workspaceID, chrome: chrome)
            ?? singlePaneRects(workspaceID: workspaceID, chrome: chrome)
    }

    /// Computes projected rects for a newly inserted row below `pane` in its column.
    public func projectedNewRowRects(
        below pane: PaneID,
        in layout: ScreenLayout,
        heightPermille: Int? = nil,
        workspaceID: String? = nil,
        chrome: PaneChrome = .terminal()
    ) -> Rects? {
        let clampedHeight = heightPermille.map {
            min(max($0, LayoutRow.heightRange.lowerBound), LayoutRow.heightRange.upperBound)
        }
        switch layout {
        case .splits:
            let ratio = clampedHeight.map { Double(1000 - $0) / 1000.0 } ?? 0.5
            return projectedSplitRects(splitting: pane, in: layout, axis: .vertical, ratio: ratio, workspaceID: workspaceID, chrome: chrome)
        case let .columns(columns):
            var updated = columns
            guard let colIndex = updated.firstIndex(where: { $0.root.contains(pane) || $0.rows.contains { $0.root.contains(pane) } }) else {
                return nil
            }
            var column = updated[colIndex]
            let newRowHeight = clampedHeight ?? 500
            let newRow = LayoutRow(id: Self.projectedRowID, height: newRowHeight, root: .leaf(Self.projectedPaneID))
            if column.hasRows {
                let rowIndex = column.rows.firstIndex { $0.root.contains(pane) } ?? (column.rows.count - 1)
                column.rows.insert(newRow, at: rowIndex + 1)
            } else {
                let firstHeight = max(LayoutRow.heightRange.lowerBound, 1000 - newRowHeight)
                let firstRow = LayoutRow(id: RowID(rawValue: "__existing-row"), height: firstHeight, root: column.root)
                column.rows = [firstRow, newRow]
            }
            column.root = .split(Self.projectedSplitID, axis: .vertical, ratio: 0.5, a: column.root, b: .leaf(Self.projectedPaneID))
            updated[colIndex] = column
            return rects(for: Self.projectedPaneID, in: .columns(updated), workspaceID: workspaceID, chrome: chrome)
        }
    }

    /// Computes rects for a pane whose padded rect is already known (e.g. inside `PaneContentView`).
    public static func rectsForPaneBounds(
        _ paneBounds: CGRect,
        scale: CGFloat,
        chrome: PaneChrome,
        chromeMetrics: PaneChromeMetrics
    ) -> CGRect {
        contentHostRect(in: paneBounds, chrome: chrome, chromeMetrics: chromeMetrics, scale: scale)
    }

    /// Target content-host bounds when installing a view into a pane:
    /// - When the pane has valid bounds and the view uses non-`fillsPane` chrome (terminals, or New Tab pages under
    ///   `.separate` omnibar placement), returns exact chrome-inset bounds so switching from a tab-row-sharing chat or
    ///   browser band avoids a vertical layout shift.
    /// - When the pane is still unplaced (`0x0`, e.g. a brand-new Cmd-D split pane before commit), resolves `projected`
    ///   (or preserves a pre-sized view's non-zero frame) instead of crushing the view to `0x0`.
    public static func installHostBounds(
        paneBounds: CGRect,
        hostBounds: CGRect,
        viewSize: CGSize,
        usesTerminalChrome: Bool,
        preservesPreSized: Bool,
        projected: () -> CGSize?,
        chrome: PaneChrome,
        chromeMetrics: PaneChromeMetrics,
        scale: CGFloat
    ) -> CGRect {
        if paneBounds.width >= 1, paneBounds.height >= 1 {
            guard usesTerminalChrome else { return hostBounds }
            return CGRect(origin: .zero, size: contentHostRect(in: paneBounds, chrome: chrome, chromeMetrics: chromeMetrics, scale: scale).size)
        }
        guard hostBounds.width < 1 || hostBounds.height < 1 else { return hostBounds }
        if let size = projected(), size.width >= 1, size.height >= 1 { return CGRect(origin: .zero, size: size) }
        if preservesPreSized, viewSize.width >= 1, viewSize.height >= 1 { return CGRect(origin: .zero, size: viewSize) }
        return hostBounds
    }

    /// Content-host size for a newly split pane of `paneSize`, independent of the source pane's bounds or hidden strip.
    public static func splitContentSize(
        for paneSize: CGSize,
        barOnBottom: Bool,
        verticalTabWidth: CGFloat,
        chromeMetrics: PaneChromeMetrics,
        scale: CGFloat
    ) -> CGSize {
        contentHostRect(
            in: CGRect(origin: .zero, size: paneSize),
            chrome: .terminal(barOnBottom: barOnBottom, verticalTabWidth: verticalTabWidth),
            chromeMetrics: chromeMetrics,
            scale: scale
        ).size
    }

    private func makeRects(workspace: CGRect, layout: CGRect, cell: CGRect, chrome: PaneChrome) -> Rects {
        let padded = PaneChromeGeometry.contentRect(forCell: cell, style: style)
        let host = Self.contentHostRect(
            in: CGRect(origin: .zero, size: padded.size),
            chrome: chrome,
            chromeMetrics: chromeMetrics,
            scale: windowScale
        )
        return Rects(workspace: workspace, layout: layout, cell: cell, padded: padded, contentHost: host, scale: windowScale)
    }
}
