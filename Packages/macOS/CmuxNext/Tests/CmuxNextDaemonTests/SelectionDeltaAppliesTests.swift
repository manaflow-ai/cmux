@testable import CmuxNextDaemon
import Foundation
import Testing

/// A `selection-changed` carries one workspace's whole selection, and the store applies it with no snapshot:
/// the active screen, each screen's active pane, each pane's active tab and focus stamp. The daemon sends that
/// delta alone for a tab select, a pane focus, a screen select and a workspace select (no `tree-changed`), so it
/// is all the app gets for them, also for a workspace no window shows: the store holds every workspace's
/// selection, and a hidden one that kept its old selection would show the wrong tab when it is shown next.
@MainActor @Suite struct SelectionDeltaAppliesTests {
    /// Workspaces 1 and 2, each with screens `w * 100` (active) and `w * 100 + 1`; the first screen has panes
    /// `w * 10` (active, two tabs, the first selected) and `w * 10 + 1` (one tab).
    private func store() -> DaemonStore {
        let store = DaemonStore()
        let workspaces = (1...2).map { w -> WorkspaceSnapshot in
            let a = UInt64(w * 10), b = a + 1, c = a + 2, base = UInt64(w * 1_000)
            let first = PaneSnapshot(id: PaneID(rawValue: a), tabs: [TabSnapshot(surface: SurfaceID(rawValue: base + 1)), TabSnapshot(surface: SurfaceID(rawValue: base + 2))])
            let second = PaneSnapshot(id: PaneID(rawValue: b), tabs: [TabSnapshot(surface: SurfaceID(rawValue: base + 3))])
            let lone = PaneSnapshot(id: PaneID(rawValue: c), tabs: [TabSnapshot(surface: SurfaceID(rawValue: base + 4))])
            let layout = LayoutNode.split(id: nil, resourceID: nil, direction: .right, ratio: 0.5, a: .leaf(first.id), b: .leaf(second.id))
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(w)), key: nil, name: "workspace-\(w)", screens: [
                ScreenSnapshot(id: ScreenID(rawValue: UInt64(w * 100)), layout: layout, panes: [first, second]),
                ScreenSnapshot(id: ScreenID(rawValue: UInt64(w * 100 + 1)), layout: .leaf(lone.id), panes: [lone]),
            ])
        }
        store.apply(snapshot: DaemonTree(workspaceRevision: 1, workspaces: workspaces))
        return store
    }

    /// What the store holds of workspace `handle`'s selection: per screen, whether it is active, its active pane,
    /// and each pane's active tab and focus stamp.
    private func selection(_ handle: UInt64, in store: DaemonStore) -> [String] {
        (store.workspace(handle: WorkspaceHandle(rawValue: handle))?.screens ?? []).map { screen in
            let panes = screen.panes.map { "\($0.handle.rawValue):\($0.defaultTabIndex)@\($0.focusedAt)" }.joined(separator: ",")
            return "\(screen.handle.rawValue) active=\(screen.isActive) pane=\(screen.defaultPane?.rawValue ?? 0) [\(panes)]"
        }
    }

    @Test func aSelectionDeltaOfAWorkspaceSetsItsScreensPanesAndTabsWithNoSnapshot() {
        let store = store()
        let untouched = selection(1, in: store)
        let delta = SelectionDelta(workspace: 2, screens: [
            .init(id: 200, active: false, activePane: 21, panes: [.init(id: 20, activeTab: 1, focusedAt: 7), .init(id: 21, activeTab: 0, focusedAt: 9)]),
            .init(id: 201, active: true, activePane: 22, panes: [.init(id: 22, activeTab: 0, focusedAt: 8)]),
        ])

        #expect(store.apply(.selectionChanged(delta)) == DaemonStore.Followup.none, "a selection needs no snapshot")

        #expect(selection(2, in: store) == ["200 active=false pane=21 [20:1@7,21:0@9]", "201 active=true pane=22 [22:0@8]"])
        #expect(selection(1, in: store) == untouched, "the delta of one workspace changed another's selection")
    }

    @Test func aSelectionDeltaSkipsWhatTheStoreDoesNotHoldAndAsksForNoSnapshot() {
        let store = store()
        let before = selection(2, in: store)
        // A workspace the store does not hold, and a screen of workspace 2 it does not hold: their own add deltas
        // carry their selection.
        #expect(store.apply(.selectionChanged(SelectionDelta(workspace: 9, screens: []))) == DaemonStore.Followup.none)
        let partial = SelectionDelta(workspace: 2, screens: [.init(id: 299, active: true, activePane: 99, panes: [.init(id: 98, activeTab: 3, focusedAt: 1)])])
        #expect(store.apply(.selectionChanged(partial)) == DaemonStore.Followup.none)
        #expect(selection(2, in: store) == before)
    }
}
