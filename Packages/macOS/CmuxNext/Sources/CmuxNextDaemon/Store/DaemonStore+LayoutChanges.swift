import Foundation

extension DaemonStore {
    /// Applies one `layout-changed` that carries its layout: it patches its
    /// screen. A drag of this app sends only its end, so the one echo it
    /// gets is its final value. A layout whose panes differ from the
    /// screen's (a structural change the pane deltas have not brought yet,
    /// or missed) needs a snapshot.
    func applyLayoutChange(screen handle: ScreenID, layout: ScreenLayoutDelta) -> Followup {
        // A focus that moved inside a stack (the same panes, another active
        // one) changes `focused_at` and the active screen too, which only
        // the tree carries.
        guard let screen = screen(handle), Self.placesPanes(of: screen, layout),
              layout.activePane == screen.defaultPane || Set(screen.layout.paneIDs) != Set(layout.layout.paneIDs) else {
            return .resync
        }
        screen.applyLayout(layout)
        return .none
    }

    /// The layout places exactly the screen's panes.
    static func placesPanes(of screen: ScreenModel, _ layout: ScreenLayoutDelta) -> Bool {
        Set(layout.layout.paneIDs) == Set(screen.panes.map(\.handle))
    }
}

enum PaneDeltaApply {
    /// Applies `.paneAdded` while preserving `TabModel` `===` identity and client-side state
    /// (live presence, optimistic unread/attention flags, monotonic activity baselines) for any
    /// tab moved out of another pane (e.g. `move-tab-to-split` / `move-tab-to-column`).
    @MainActor static func applyPaneAdded(_ delta: PaneDelta, to screen: ScreenModel, in store: DaemonStore) {
        let paneID = PaneModel.identity(delta.entity)
        let target = screen.panes.first(where: { $0.id == paneID }) ?? store.provisionalPanes[paneID]
        var movedAny = false
        let pane: PaneModel
        if let existing = screen.panes.first(where: { $0.id == paneID }) {
            existing.update(delta.entity) { adoptTab($0, excluding: target, in: store, movedAny: &movedAny) }
            pane = existing
        } else {
            let index = min(max(delta.index ?? screen.panes.count, 0), screen.panes.count)
            if let provisional = store.provisionalPanes.removeValue(forKey: paneID) {
                provisional.update(delta.entity) { adoptTab($0, excluding: target, in: store, movedAny: &movedAny) }
                pane = provisional
            } else {
                pane = PaneModel(delta.entity) { adoptTab($0, excluding: target, in: store, movedAny: &movedAny) }
            }
            screen.panes.insert(pane, at: index)
        }
        // If `pane` already held a record for a moved surface before `update`, drop any stale copy in another pane.
        for tab in pane.tabs {
            for record in store.index.tabs(onSurface: tab.surface) {
                guard let holder = store.index.pane(holding: record), holder !== pane else { continue }
                _ = holder.removeTab(surface: tab.surface)
                store.index.remove(record)
                movedAny = true
            }
        }
        if movedAny { store.index.noteTabOrderChanged() }
        store.indexed(pane, in: screen)
    }

    @MainActor private static func adoptTab(
        _ snap: TabSnapshot,
        excluding target: PaneModel?,
        in store: DaemonStore,
        movedAny: inout Bool
    ) -> TabModel {
        var adopted: TabModel?
        for record in store.index.tabs(onSurface: snap.surface) {
            guard let holder = store.index.pane(holding: record), holder !== target else { continue }
            _ = holder.removeTab(surface: snap.surface)
            store.index.remove(record)
            if adopted == nil { adopted = record }
            movedAny = true
        }
        if let adopted {
            adopted.update(snap)
            return adopted
        }
        return TabModel(snap)
    }
}
