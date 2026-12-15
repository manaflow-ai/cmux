@testable import CmuxNextDaemon
import Foundation
import Testing

/// A `tab-changed` names where its tab is now (`pane`, `index`), and the store moves the record there with no
/// snapshot. The daemon sends that delta alone for a tab move between panes that exist and for a reorder inside a
/// pane (no `tree-changed` after it), so the delta is all a client gets: a store that only refreshed the tab's
/// fields would keep the old order until some later resync.
@MainActor @Suite struct TabChangedPlacesTheTabTests {
    /// Workspace 1: pane 10 holds surfaces 1, 2 and 3 in that order; pane 11 beside it holds surface 4.
    private func store() -> DaemonStore {
        let store = DaemonStore()
        let pane = PaneSnapshot(id: 10, tabs: [TabSnapshot(surface: 1), TabSnapshot(surface: 2), TabSnapshot(surface: 3)])
        let other = PaneSnapshot(id: 11, tabs: [TabSnapshot(surface: 4)])
        let layout = LayoutNode.split(id: nil, resourceID: nil, direction: .right, ratio: 0.5, a: .leaf(10), b: .leaf(11))
        let screen = ScreenSnapshot(id: 100, layout: layout, panes: [pane, other])
        store.apply(snapshot: DaemonTree(workspaceRevision: 1,
                                         workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "workspace-1", screens: [screen])]))
        return store
    }

    private func order(_ pane: PaneID, in store: DaemonStore) -> [UInt64] {
        store.pane(pane)?.tabs.map(\.surface.rawValue) ?? []
    }

    private func changed(_ surface: SurfaceID, pane: PaneID, index: Int) -> DaemonEvent {
        .tabChanged(TabDelta(workspace: 1, screen: 100, pane: pane, surface: surface, index: index, entity: TabSnapshot(surface: surface)))
    }

    @Test func aTabChangedThatNamesANewIndexReordersItsPane() {
        let store = store()
        let record = store.tab(surface: 3)
        let revision = store.tabListRevision

        #expect(store.apply(changed(3, pane: 10, index: 0)) == DaemonStore.Followup.none, "a reorder needs no snapshot")

        #expect(order(10, in: store) == [3, 1, 2])
        #expect(store.tab(surface: 3) === record, "the moved tab keeps its record")
        #expect(store.tabListRevision != revision, "readers of the tab lists hear the new order")
        #expect(order(11, in: store) == [4])
    }

    @Test func aTabChangedThatNamesAnotherPaneMovesTheTabThereAtItsIndex() {
        let store = store()
        let record = store.tab(surface: 2)

        #expect(store.apply(changed(2, pane: 11, index: 0)) == DaemonStore.Followup.none, "a move between panes that exist needs no snapshot")

        #expect(order(10, in: store) == [1, 3])
        #expect(order(11, in: store) == [2, 4])
        #expect(store.tab(surface: 2) === record)
        #expect(store.pane(containing: 2)?.handle == 11)
    }

    @Test func aTabChangedThatNamesTheSamePlaceMovesNothing() {
        let store = store()
        #expect(store.apply(changed(2, pane: 10, index: 1)) == DaemonStore.Followup.none)
        #expect(order(10, in: store) == [1, 2, 3])
    }
}
