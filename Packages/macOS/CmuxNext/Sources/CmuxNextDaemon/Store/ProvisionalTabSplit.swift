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
/// It shows only a move the daemon makes as shown: the tab's pane keeps another tab, so no pane closes and nothing
/// respawns. Any other move (a pane's only tab, a zoomed or stacked target) shows nothing and waits for the daemon.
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
            // The pane keeps a tab (the daemon refuses to split a pane's only tab out without a respawn), and a zoomed
            // screen shows one pane: both wait for the daemon's layout.
            guard pane.tabs.count > 1, store.screen(containing: target)?.zoomedPane == nil else { return nil }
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
