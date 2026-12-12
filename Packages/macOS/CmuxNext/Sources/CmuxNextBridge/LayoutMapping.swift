public import CmuxNextDaemon
public import CmuxNextLayout
import CoreGraphics

/// Maps one daemon workspace (screens, split trees, scrolling columns) into
/// `LayoutScreen`s keyed by durable ids.
///
/// Rules (REWRITE.md Integration notes): a daemon `stack` becomes one leaf
/// showing its expanded pane; a zoomed pane fills its screen; unknown node
/// types drop out and their sibling takes the space. A floating pane
/// (`floating-panes-v1`) drops out of the tiled layout the same way and is
/// listed in `LayoutScreen.floating`.
public struct LayoutMapping {
    public static let shared = Self()
    public struct Result: Equatable, Sendable {
        public var screens: [LayoutScreen]
        public var handles: LayoutHandleMap
        /// The screens whose layout record still names a pane the screen no longer holds: a close's `pane-closed` is
        /// applied and the `layout-changed` of the same close is not (two events). Such a screen maps to its old
        /// sizes without the pane (``node(_:paneIDs:handles:)`` drops the leaf), which is not what the daemon holds.
        public var lagging: Set<LayoutScreenID> = []
    }

    public func map(_ workspace: WorkspaceModel) -> Result {
        var handles = LayoutHandleMap()
        var screens: [LayoutScreen] = []
        var lagging: Set<LayoutScreenID> = []
        for screen in workspace.screens {
            var paneIDs: [DaemonPaneID: LayoutPaneID] = [:]
            for pane in screen.panes {
                let id = LayoutPaneID(pane.id)
                paneIDs[pane.handle] = id
                handles.addPane(id, handle: pane.handle)
            }
            let screenID = LayoutScreenID(screen.id)
            handles.screens[screenID] = screen.handle
            let zoomed = screen.zoomedPane.flatMap { paneIDs[$0] } != nil
            // A zoomed pane fills its screen, whether it floats or not: the floating panes come back with the unzoom.
            let floating = zoomed ? [] : floatingPanes(of: screen, paneIDs: paneIDs)
            var tiled = paneIDs
            for entry in screen.floating where !floating.isEmpty { tiled[entry.pane] = nil }
            guard let layout = layout(of: screen, paneIDs: tiled, handles: &handles) else { continue }
            if Self.layoutLags(screen, paneIDs: paneIDs) { lagging.insert(screenID) }
            let covered = zoomed ? Set(paneIDs.values).subtracting(layout.panes) : nil
            screens.append(LayoutScreen(id: screenID, name: screen.name ?? "", layout: layout, zoomed: zoomed,
                                        hiddenDividers: hiddenDividers(of: screen, in: layout, handles: handles),
                                        floating: floating, coveredPanes: covered))
        }
        return Result(screens: screens, handles: handles, lagging: lagging)
    }

    /// Whether `screen`'s layout record names a pane that is not among its panes (``Result/lagging``).
    static func layoutLags(_ screen: ScreenModel, paneIDs: [DaemonPaneID: LayoutPaneID]) -> Bool {
        let named = screen.columns.isEmpty ? screen.layout.paneIDs : screen.columns.flatMap(\.layout.paneIDs)
        return named.contains { paneIDs[$0] == nil }
    }

    /// The screen's floating panes, back to front. The daemon keeps at least one pane tiled; a list that names every
    /// pane of the screen (a daemon fault) is no list, so the screen still shows each pane.
    func floatingPanes(of screen: ScreenModel, paneIDs: [DaemonPaneID: LayoutPaneID]) -> [LayoutFloatingPane] {
        guard !screen.floating.isEmpty else { return [] }
        var seen: Set<LayoutPaneID> = []
        var list: [LayoutFloatingPane] = []
        for entry in screen.floating {
            guard let id = paneIDs[entry.pane], seen.insert(id).inserted else { continue }
            let frame = CGRect(x: entry.frame.x, y: entry.frame.y, width: entry.frame.w, height: entry.frame.h)
            list.append(LayoutFloatingPane(pane: id, frame: LayoutFloatingPane.clamped(frame)))
        }
        return list.count < paneIDs.count ? list : []
    }

    /// The layout ids of the screen's splits whose divider the daemon hides (`hidden_dividers`), among the ones it shows.
    func hiddenDividers(of screen: ScreenModel, in layout: ScreenLayout, handles: LayoutHandleMap) -> Set<LayoutSplitID> {
        guard !screen.hiddenDividers.isEmpty else { return [] }
        let trees: [SplitNode] = switch layout {
        case let .splits(root): [root]
        case let .columns(columns): columns.flatMap(\.trees)
        }
        return Set(trees.flatMap(\.splits).filter { handles.splits[$0].map(screen.hiddenDividers.contains) == true })
    }

    func layout(of screen: ScreenModel, paneIDs: [DaemonPaneID: LayoutPaneID],
                       handles: inout LayoutHandleMap) -> ScreenLayout? {
        if let zoomed = screen.zoomedPane, let id = paneIDs[zoomed] {
            return .splits(.leaf(id))
        }
        if !screen.columns.isEmpty {
            let columns = screen.columns.compactMap { self.column($0, paneIDs: paneIDs, handles: &handles) }
            return columns.isEmpty ? nil : .columns(columns)
        }
        return node(screen.layout, paneIDs: paneIDs, handles: &handles).map(ScreenLayout.splits)
    }

    /// One daemon column. Its rows (`rows-v1`) map with their trees; a row
    /// with nothing to show drops out, and one row left is a column
    /// without rows. `root` stays the compat chain.
    public func column(_ column: ColumnSnapshot, paneIDs: [DaemonPaneID: LayoutPaneID],
                       handles: inout LayoutHandleMap) -> LayoutColumn? {
        guard let root = node(column.layout, paneIDs: paneIDs, handles: &handles) else { return nil }
        let id = LayoutHandleMap.columnID(column.id)
        handles.columns[id] = column.id
        let width = min(max(column.width, ColumnWidthPreset.widthRange.lowerBound), ColumnWidthPreset.widthRange.upperBound)
        var rows: [LayoutRow] = []
        var rowHandles: [LayoutRowID: DaemonRowID] = [:]
        for row in column.rows {
            guard let tree = node(row.layout, paneIDs: paneIDs, handles: &handles) else { continue }
            let rowID = LayoutHandleMap.rowID(row.id)
            rowHandles[rowID] = row.id
            let height = min(max(row.height, LayoutRow.heightRange.lowerBound), LayoutRow.heightRange.upperBound)
            rows.append(LayoutRow(id: rowID, height: height, root: tree))
        }
        if rows.count < 2 {
            rows = []
        } else {
            handles.rows.merge(rowHandles) { _, new in new }
        }
        return LayoutColumn(id: id, width: width, root: root, dock: column.dock.map(Self.dock), rows: rows)
    }

    /// Daemon `columns[].dock` as the layout's dock.
    public nonisolated static func dock(_ snapshot: DockSnapshot) -> DockColumn {
        let edge: DockEdge = switch snapshot.edge {
        case .left: .left
        case .right: .right
        case .top: .top
        case .bottom: .bottom
        }
        return DockColumn(edge: edge, mode: snapshot.mode == .overlay ? .overlay : .docked,
                          role: snapshot.role.map { _ in .agentChat },
                          isPinned: snapshot.isPinned, allowsTabs: snapshot.allowsTabs)
    }

    /// The layout's dock as the daemon's value. Top and bottom need a daemon
    /// that serves `edge-docks-v1`; `ColumnDocking.apply` and the
    /// intent sender check that before sending.
    public nonisolated static func snapshot(_ dock: DockColumn) -> DockSnapshot {
        let edge: DockSnapshot.Edge = switch dock.edge {
        case .left: .left
        case .right: .right
        case .top: .top
        case .bottom: .bottom
        }
        return DockSnapshot(edge: edge, mode: dock.mode == .overlay ? .overlay : .docked,
                            role: dock.role.map { _ in .agentChat },
                            isPinned: dock.isPinned, allowsTabs: dock.allowsTabs)
    }

    /// Converts one daemon layout node. Nil when nothing in it can be shown. A split is keyed by
    /// its public id (`split-client-split-id-v1`), which an optimistic split and the daemon's echo
    /// share, so the echo maps to the tree already shown.
    public func node(_ node: LayoutNode, paneIDs: [DaemonPaneID: LayoutPaneID],
                     handles: inout LayoutHandleMap) -> SplitNode? {
        switch node {
        case .leaf(let pane):
            return paneIDs[pane].map(SplitNode.leaf)
        case .stack(let panes, let expanded):
            let shown = paneIDs[expanded] ?? panes.lazy.compactMap { paneIDs[$0] }.first
            return shown.map(SplitNode.leaf)
        case .split(let splitHandle, let resourceID, let direction, let ratio, let a, let b):
            let first = self.node(a, paneIDs: paneIDs, handles: &handles)
            let second = self.node(b, paneIDs: paneIDs, handles: &handles)
            guard let first else { return second }
            guard let second else { return first }
            let id = LayoutHandleMap.splitID(resourceID, handle: splitHandle, firstPane: first.panes.first)
            // A provisional split has no handle: its divider sends nothing until the daemon's split arrives.
            if let splitHandle { handles.splits[id] = splitHandle }
            let axis: SplitAxis = direction == .right ? .horizontal : .vertical
            let clamped = min(max(ratio, SplitRatio.range.lowerBound), SplitRatio.range.upperBound)
            return .split(id, axis: axis, ratio: clamped, a: first, b: second)
        case .unknown:
            return nil
        }
    }
}
