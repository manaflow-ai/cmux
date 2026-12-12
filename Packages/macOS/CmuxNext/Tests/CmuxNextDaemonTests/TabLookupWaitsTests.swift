@testable import CmuxNextDaemon
import Foundation
import Testing

/// A lookup of one tab (`DaemonStore.tab(id:)`, `pane(holding:)`, ...) wakes its tracked reader when that tab comes,
/// goes or sits in another pane, and for no other tab (StoreIndex+TabWaits.swift; main-thread-scheduling.md G4).
/// Before, every lookup read `tabListRevision`: one batch about one workspace woke one reader per tab of the session.
/// Counts at W = 200 and W = 2,000 workspaces must be equal: what a batch wakes is what it changed.
@MainActor @Suite struct TabLookupWaitsTests {
    nonisolated static let sizes = [200, 2_000]

    /// Workspace `w` (1...): screen `w`, pane `w`, two tabs with surfaces `w * 10` and `w * 10 + 1`.
    static func tree(_ count: Int) -> DaemonTree {
        DaemonTree(workspaces: (1...count).map { workspace in
            let base = UInt64(workspace) * 10
            let pane = PaneSnapshot(id: PaneID(rawValue: UInt64(workspace)), tabs: [
                TabSnapshot(surface: SurfaceID(rawValue: base), title: "a"), TabSnapshot(surface: SurfaceID(rawValue: base + 1), title: "b"),
            ])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(workspace)), layout: .leaf(pane.id), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(workspace)), key: nil, name: "w\(workspace)", screens: [screen])
        })
    }

    /// One armed tracking per tab of the session, each reading its own tab by id and the pane that holds it; counts
    /// the trackings a change ends.
    @MainActor final class Readers {
        var woken = 0

        func arm(_ store: DaemonStore, _ ids: [String]) {
            for id in ids { arm { _ = store.tab(id: id).flatMap { store.pane(holding: $0) } } }
        }

        func arm(_ read: () -> Void) {
            withObservationTracking(read) { [weak self] in
                MainActor.assumeIsolated { self?.woken += 1 }
            }
        }
    }

    static func tabAdded(workspace: Int, surface: UInt64, sequence: UInt64) -> DaemonEventEnvelope {
        let id = SurfaceID(rawValue: surface)
        return DaemonEventEnvelope(sequence: sequence, event: .tabAdded(TabDelta(
            workspace: WorkspaceHandle(rawValue: UInt64(workspace)), screen: ScreenID(rawValue: UInt64(workspace)),
            pane: PaneID(rawValue: UInt64(workspace)), surface: id, index: 2, entity: TabSnapshot(surface: id, title: "new"),
            clientTransactionID: nil)))
    }

    @Test(arguments: sizes)
    func aTabThatOpensInOneWorkspaceWakesNoReaderOfAnotherTab(_ count: Int) throws {
        let store = DaemonStore()
        store.apply(snapshot: Self.tree(count))
        let ids = store.liveTabs.map(\.id)
        try #require(ids.count == count * 2)
        let readers = Readers()
        readers.arm(store, ids)
        let lookups = store.tabLookupsWoken, revision = store.tabListRevision

        _ = store.apply(batch: [Self.tabAdded(workspace: 1, surface: UInt64(count) * 10 + 100, sequence: 1)])

        #expect(store.tabListRevision != revision, "fixture: the batch added no tab")
        #expect(readers.woken == 0, "a tab that opened in workspace 1 woke \(readers.woken) readers of other tabs among \(count) workspaces")
        #expect(store.tabLookupsWoken == lookups, "the store woke \(store.tabLookupsWoken - lookups) tab lookups for a tab nothing had looked up")
    }

    @Test(arguments: sizes)
    func aSnapshotThatAppliesTheSameTreeAgainWakesNoReader(_ count: Int) {
        let store = DaemonStore()
        store.apply(snapshot: Self.tree(count))
        let readers = Readers()
        readers.arm(store, store.liveTabs.map(\.id))

        store.apply(snapshot: Self.tree(count))

        #expect(readers.woken == 0, "the same tree applied again woke \(readers.woken) readers among \(count) workspaces")
    }

    @Test(arguments: sizes)
    func aTabThatClosesWakesItsOwnReaderOnly(_ count: Int) throws {
        let store = DaemonStore()
        store.apply(snapshot: Self.tree(count))
        let readers = Readers()
        readers.arm(store, store.liveTabs.map(\.id))
        let closed = SurfaceID(rawValue: 21)
        let id = try #require(store.tab(surface: closed)?.id)

        _ = store.apply(batch: [DaemonEventEnvelope(sequence: 1, event: .tabClosed(TabDelta(
            workspace: WorkspaceHandle(rawValue: 2), screen: ScreenID(rawValue: 2), pane: PaneID(rawValue: 2), surface: closed, index: nil,
            entity: TabSnapshot(surface: closed), clientTransactionID: nil)))])

        #expect(store.tab(id: id) == nil, "fixture: the tab did not close")
        #expect(readers.woken == 1, "one closed tab woke \(readers.woken) readers among \(count) workspaces, not its own 1")
    }

    @Test func aReaderOfATabThatIsNotListedYetWakesWhenItComes() throws {
        let store = DaemonStore()
        store.apply(snapshot: Self.tree(3))
        let surface: UInt64 = 900
        let reader = Readers()
        // The id the store gives a tab is its own rule: ask by surface through the pane lookup.
        reader.arm { _ = store.pane(containing: SurfaceID(rawValue: surface)) }

        _ = store.apply(batch: [Self.tabAdded(workspace: 3, surface: surface + 1, sequence: 1)])
        #expect(reader.woken == 0, "another tab's coming woke the reader")
        _ = store.apply(batch: [Self.tabAdded(workspace: 3, surface: surface, sequence: 2)])
        #expect(reader.woken == 1, "the tab's own coming woke its reader \(reader.woken) times")
        #expect(store.pane(containing: SurfaceID(rawValue: surface))?.handle == PaneID(rawValue: 3))
    }
}
