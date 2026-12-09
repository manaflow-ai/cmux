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
    /// When an added pane already carries a surface moved out of another pane (e.g.
    /// `move-tab-to-split` / `move-tab-to-column`), remove the stale copy from the
    /// old holder immediately so `pane-added` never leaves duplicate tabs across panes
    /// or confuses pending `ProvisionalTabSplit` / `ProvisionalDock` overlays if
    /// `pane-added` and `tab-changed` arrive in separate batches.
    @MainActor static func detachMovedTabs(of pane: PaneModel, index: inout StoreIndex) {
        for tab in pane.tabs {
            for record in index.tabs(onSurface: tab.surface) {
                guard let holder = index.pane(holding: record), holder !== pane else { continue }
                if tab.presence == nil, let presence = record.presence { tab.setPresence(presence) }
                _ = holder.removeTab(surface: tab.surface)
                index.remove(record)
            }
        }
    }
}
