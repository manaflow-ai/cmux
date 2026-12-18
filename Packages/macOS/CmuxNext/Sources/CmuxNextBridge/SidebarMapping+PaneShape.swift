public import CmuxNextDaemon
import CmuxNextLayout
public import CmuxNextSidebar

/// The hover card's miniature of a workspace's splits (``SidebarPaneShape``), read from its shown screen's tree:
/// each pane's share, its front tab (whose picture the tile shows, #51768) and its focus.
extension SidebarMapping {
    /// The shown screen's split layout; nil when it shows one pane (or is zoomed to one), so a one-pane card draws
    /// no miniature. Ratios are rounded to hundredths: a divider drag does not re-map the row each point.
    @MainActor
    public static func paneShape(_ workspace: WorkspaceModel) -> SidebarPaneShape? {
        guard let screen = workspace.screens.first(where: \.isActive) ?? workspace.screens.first,
              screen.zoomedPane == nil else { return nil }
        let focused = screen.panes.max(by: { $0.focusedAt < $1.focusedAt })?.handle
        func roundShare(_ value: Double) -> Double { (value * 100).rounded() / 100 }
        func pane(_ handle: PaneID) -> SidebarPaneShape {
            let model = screen.pane(handle)
            let tab = model.flatMap { $0.tabs.indices.contains($0.defaultTabIndex) ? $0.tabs[$0.defaultTabIndex] : $0.tabs.first }
            return .pane(.init(kind: tab.map(kind), tab: tab.map { TabID($0.id) }, focused: handle == focused))
        }
        func shape(_ node: LayoutNode) -> SidebarPaneShape? {
            switch node {
            case .leaf(let handle): pane(handle)
            case let .split(_, _, direction, ratio, a, b):
                switch (shape(a), shape(b)) {
                case let (a?, b?): .split(axis: direction == .right ? .horizontal : .vertical, ratio: roundShare(ratio), a, b)
                case let (one?, nil), let (nil, one?): one
                case (nil, nil): nil
                }
            case let .stack(_, expanded): pane(expanded)
            case .unknown: nil
            }
        }
        func verticalRows(_ rows: [(height: Double, shape: SidebarPaneShape)]) -> SidebarPaneShape? {
            guard let first = rows.first else { return nil }
            let rest = Array(rows.dropFirst())
            guard let lower = verticalRows(rest) else { return first.shape }
            let total = first.height + rest.reduce(0) { $0 + $1.height }
            let ratio = total > 0 ? first.height / total : 0.5
            return .split(axis: .vertical, ratio: roundShare(ratio), first.shape, lower)
        }
        func columnShape(_ column: ColumnSnapshot) -> SidebarPaneShape? {
            if column.rows.count > 1 {
                let mapped = column.rows.compactMap { row in
                    shape(row.layout).map { (height: max(1, Double(row.height)), shape: $0) }
                }
                if mapped.count > 1 { return verticalRows(mapped) }
            }
            return shape(column.layout)
        }
        let made: SidebarPaneShape?
        if screen.columns.count > 1 {
            made = Self.columnsShape(screen.columns, shapeOf: columnShape, round: roundShare)
        } else if let only = screen.columns.first {
            made = columnShape(only)
        } else {
            made = shape(screen.layout)
        }
        guard let made, made.paneCount > 1 else { return nil }
        return made
    }

    /// Maps a multi-column screen into ``SidebarPaneShape`` preserving ``DockStripGeometry`` proportions:
    /// a docked side column's width is a share of the whole viewport, whereas scrolling strip columns share
    /// the remaining horizontal viewport (`1 - leftShare - rightShare`), and top/bottom dock bands wrap the
    /// horizontal row vertically at their band shares.
    private static func columnsShape(_ columns: [ColumnSnapshot], shapeOf: (ColumnSnapshot) -> SidebarPaneShape?,
                                     round: (Double) -> Double) -> SidebarPaneShape? {
        var left: (column: ColumnSnapshot, shape: SidebarPaneShape)?
        var right: (column: ColumnSnapshot, shape: SidebarPaneShape)?
        var top: (column: ColumnSnapshot, shape: SidebarPaneShape)?
        var bottom: (column: ColumnSnapshot, shape: SidebarPaneShape)?
        var scrolling: [(column: ColumnSnapshot, shape: SidebarPaneShape)] = []
        var allMapped: [(column: ColumnSnapshot, shape: SidebarPaneShape)] = []
        for column in columns {
            guard let built = shapeOf(column) else { continue }
            allMapped.append((column, built))
            switch column.dock?.edge {
            case .left? where left == nil: left = (column, built)
            case .right? where right == nil: right = (column, built)
            case .top? where top == nil: top = (column, built)
            case .bottom? where bottom == nil: bottom = (column, built)
            default: scrolling.append((column, built))
            }
        }
        // S2 (DockStripGeometry): if every column would be a dock, show them all in the strip.
        if scrolling.isEmpty {
            (left, right, top, bottom, scrolling) = (nil, nil, nil, nil, allMapped)
        }
        let maxSide = (left != nil && right != nil) ? Double(DockStripGeometry.maxShareBoth) : Double(DockStripGeometry.maxShare)
        let leftShare = left.map { min(max(0.05, $0.column.width), maxSide) } ?? 0
        let rightShare = right.map { min(max(0.05, $0.column.width), maxSide) } ?? 0
        let stripShare = max(0, 1.0 - leftShare - rightShare)
        let scrollingTotal = scrolling.reduce(0.0) { $0 + max(0.05, $1.column.width) }
        var row: [SidebarPaneShape.Column] = []
        if let left {
            row.append(.init(width: round(leftShare), shape: left.shape))
        }
        for entry in scrolling {
            let weight = max(0.05, entry.column.width)
            let share = scrollingTotal > 0 ? stripShare * (weight / scrollingTotal) : 0
            row.append(.init(width: round(share), shape: entry.shape))
        }
        if let right {
            row.append(.init(width: round(rightShare), shape: right.shape))
        }
        guard var middle: SidebarPaneShape = row.count > 1 ? .row(row) : row.first?.shape else { return nil }
        let maxBand = (top != nil && bottom != nil) ? Double(DockStripGeometry.maxBandShareBoth) : Double(DockStripGeometry.maxBandShare)
        let topShare = top.map { min(max(0.05, $0.column.width), maxBand) } ?? 0
        let bottomShare = bottom.map { min(max(0.05, $0.column.width), maxBand) } ?? 0
        if let bottom {
            let remaining = max(0.05, 1.0 - topShare)
            let middleRatio = max(0.05, remaining - bottomShare) / remaining
            middle = .split(axis: .vertical, ratio: round(middleRatio), middle, bottom.shape)
        }
        if let top {
            middle = .split(axis: .vertical, ratio: round(topShare), top.shape, middle)
        }
        return middle
    }

    /// The miniature's kind for a pane's front tab: its agent, its page or its terminal.
    @MainActor
    static func kind(_ tab: TabModel) -> SidebarWorkspaceKind {
        if tab.kind == .conversation || tab.agentBrand != nil { return .harness }
        return tab.kind == .browser ? .browser : .terminal
    }
}
