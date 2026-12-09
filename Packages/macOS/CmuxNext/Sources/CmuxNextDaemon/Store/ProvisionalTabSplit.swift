import Foundation

/// The overlay of a tab moved to a new split under a client-minted pane id (`Intent.splitTab`,
/// `move-tab-to-split {pane_id}`, `tab-split-client-pane-v1`; Move Tab to New Split): in the input's turn the
/// screen's trees take a provisional pane beside the target, as a split's do (``ProvisionalSplit``, the one
/// placement rule), and the tab moves out of its pane into it, as a dock's tab does (``ProvisionalDock``). The
/// provisional pane has no tab of its own. Undone exactly: the tab goes back to its pane at its index, then the
/// pane leaves the trees. Never applied once the daemon's layout places the pane with the same public id; between
/// that pane's `pane-added` and the layout that places it, the split places the daemon's pane, whose model is the
/// provisional one updated in place (``DaemonStore/confirmedPane(_:)``).
///
/// It shows only a move the daemon makes as shown: the tab's pane keeps another tab, or it is another pane than the
/// target and the tab is its only one. That pane then holds no tab in the visible records, as a pane a tab's move
/// empties does, until the daemon's tree drops it; the command shows such a move only when its window hides the pane
/// in the same turn and the sizes that leaves are the daemon's (``DaemonStore/tabSplitLeavesShownSizes(emptying:target:direction:sizing:fitsColumns:)``).
/// Any other move (a pane's only tab on its own edge, a zoomed or stacked target) shows nothing and waits for the daemon.
@MainActor enum ProvisionalTabSplit {
    /// The tab one apply moved, so its undo puts it back exactly.
    struct MovedTab: Equatable {
        let surface: SurfaceID
        /// The pane the tab was in, and its index there.
        let source: PaneID
        let index: Int
        /// The pane it was moved into: the provisional one, or the daemon's that took it over.
        let holder: PaneID
    }

    static func apply(surface: SurfaceID, from source: PaneID, target: PaneID, direction: SplitDirection,
                      provisional: ProvisionalPane, to store: DaemonStore) -> IntentUndo? {
        guard !ProvisionalSplit.daemonPlaces(provisional, in: store), let pane = store.panesByHandle[source] else { return nil }
        let daemon = ProvisionalSplit.daemonPane(provisional, in: store)
        let from = pane.tabs.firstIndex { $0.surface == surface }
        if from != nil {
            // The pane keeps a tab, or it is not the target and leaves with its only tab (the daemon refuses to split a
            // pane's only tab off that same pane without a respawn). A zoomed screen shows one pane: it waits for the
            // daemon's layout.
            guard pane.tabs.count > 1 || source != target, store.screen(containing: target)?.zoomedPane == nil else { return nil }
        } else {
            // The daemon's records already have the tab in its new pane: only the layout is the overlay's.
            guard daemon?.tabs.contains(where: { $0.surface == surface }) == true else { return nil }
        }
        guard let split = ProvisionalSplit.apply(target: target, direction: direction, ratio: 0.5, provisional: provisional,
                                                 empty: true, to: store) else { return nil }
        guard let from else { return .splitTab(split: split, moved: nil) }
        guard let holder = store.panesByHandle[daemon?.handle ?? provisional.handle], let tab = pane.removeTab(surface: surface) else {
            // Nothing moved: the split alone would show an empty pane, so it is taken back.
            IntentOverlay.undo(split, in: store)
            return nil
        }
        holder.insertTab(tab, at: 0)
        store.index.insert(tab, in: holder)
        store.index.noteTabOrderChanged()
        return .splitTab(split: split, moved: MovedTab(surface: surface, source: source, index: from, holder: holder.handle))
    }

    static func undo(split: IntentUndo, moved: MovedTab?, in store: DaemonStore) {
        if let moved {
            guard let source = store.panesByHandle[moved.source], let tab = store.panesByHandle[moved.holder]?.removeTab(surface: moved.surface) else {
                return store.reportMirrorViolation("intent overlay undo found split tab \(moved.surface) missing from pane \(moved.holder)")
            }
            source.insertTab(tab, at: min(moved.index, source.tabs.count))
            store.index.insert(tab, in: source)
            store.index.noteTabOrderChanged()
        }
        IntentOverlay.undo(split, in: store)
    }
}

public extension DaemonStore {
    /// Whether a tab split that takes `source`'s only tab to an edge of `target` ends, at the daemon, with the sizes the
    /// window shows for it in the input's turn: the new pane placed and sized as a split's (``ProvisionalSplit``), then
    /// `source` out with its chain's close sizes (the layout's shown close). The daemon makes the same two steps
    /// (`move-tab-to-split`: the split with its `sizing`, the emptied pane's collapse with even close sizes) and then
    /// equalizes the new pane's chain once more. That last step changes sizes only when the collapse joined two runs
    /// of panes along the split's direction: `source` sat across that direction beside the target or a split along
    /// it, inside a run along it. Such a move waits for the daemon, and so does one the two steps do not cover: a pane
    /// on another screen or a zoomed one, in a stack, a dock or a column with rows, and a column's only pane when the
    /// window shares the screen out again among the columns left (`fitsColumns`: the daemon keeps their widths).
    func tabSplitLeavesShownSizes(emptying source: PaneID, target: PaneID, direction: SplitDirection, sizing: SplitSizingPolicy,
                                  fitsColumns: Bool) -> Bool {
        guard source != target, let screen = self.screen(containing: source), screen === self.screen(containing: target),
              screen.zoomedPane == nil else { return false }
        // The tree the pane leaves: its column's when the screen has columns (a chain never crosses one), else the screen's.
        var tree = screen.layout
        if !screen.columns.isEmpty {
            guard let column = screen.columns.first(where: { $0.layout.paneIDs.contains(source) }), column.dock == nil,
                  column.rows.isEmpty else { return false }
            if column.layout == .leaf(source) { return !fitsColumns }
            tree = column.layout
        }
        guard let holder = ProvisionalTabSplit.holder(of: source, in: tree) else { return false }
        // What stands in the pane's place once it left: the target's new split, or a split along the same direction.
        let along: Bool = switch holder.sibling {
        case .leaf(let pane): pane == target
        case .split(_, _, let axis, _, _, _): axis == direction
        default: false
        }
        return !(sizing == .even && holder.direction != direction && holder.around == direction && along)
    }
}

extension ProvisionalTabSplit {
    /// The split of `node` that holds the leaf `pane` directly: its direction, the pane's sibling there, and the
    /// direction of the split around it (nil: it is `node`). Nil when no split holds the leaf (it is `node` itself, in a
    /// stack, or not there).
    static func holder(of pane: PaneID, in node: LayoutNode, around: SplitDirection? = nil)
        -> (direction: SplitDirection, sibling: LayoutNode, around: SplitDirection?)? {
        guard case .split(_, _, let direction, _, let a, let b) = node else { return nil }
        if a == .leaf(pane) { return (direction, b, around) }
        if b == .leaf(pane) { return (direction, a, around) }
        return holder(of: pane, in: a, around: direction) ?? holder(of: pane, in: b, around: direction)
    }
}
