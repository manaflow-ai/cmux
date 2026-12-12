@testable import CmuxNextControl
@testable import CmuxNextDaemon
import Testing

/// A batch that marks many cached workspaces stale schedules one publish, not one per workspace (hang-watch
/// d5096048ea, cmuxterm-hq#45011): each mark started its own main-actor hop, and with a CLI read waiting on its write
/// barrier each hop built the whole topology, so a 400-workspace title burst built it 400 times on one stretch.
@MainActor
struct ControlStaleHopTests {
    private static let count: UInt64 = 400

    private static func store() -> DaemonStore {
        let store = DaemonStore()
        _ = store.apply(.connected(DaemonIdentity(generation: "boot"), generationChanged: true))
        store.apply(snapshot: DaemonTree(workspaces: (1...count).map { id in
            let pane = PaneSnapshot(id: PaneID(rawValue: id), tabs: [TabSnapshot(surface: SurfaceID(rawValue: id))])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(PaneID(rawValue: id)), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: nil, name: "w\(id)", screens: [screen])
        }))
        return store
    }

    private static func drain() async {
        for _ in 0..<40 { await Task.yield() }
    }

    @Test func aBurstAcrossEveryWorkspaceRunsOnStaleOnce() async {
        let store = Self.store()
        let cache = ControlWorkspaceInfoCache()
        var hops = 0
        cache.onStale = { hops += 1 }
        _ = ControlTopology(store: store, selectedTab: { _ in nil }, cache: cache, scope: ControlAppFactScope())
        await Self.drain()
        hops = 0

        for id in 1...Self.count { store.apply(.titleChanged(surface: SurfaceID(rawValue: id), title: "t\(id)")) }
        await Self.drain()
        print("STALEHOP workspaces=\(Self.count) hops=\(hops)")
        #expect(hops == 1, "\(hops) onStale hops for one burst over \(Self.count) workspaces (want 1; each one is a publish)")

        // The next burst after the publish schedules its own hop: the shared one is not left pending.
        let topology = ControlTopology(store: store, selectedTab: { _ in nil }, cache: cache, scope: ControlAppFactScope())
        #expect(topology.workspaces.flatMap(\.panes).flatMap(\.tabs).allSatisfy { $0.title?.hasPrefix("t") == true })
        store.apply(.titleChanged(surface: 1, title: "again"))
        await Self.drain()
        #expect(hops == 2)
    }

    @Test func titleAndEntryMarksShareTheHop() async {
        let store = Self.store()
        let cache = ControlWorkspaceInfoCache()
        var hops = 0
        cache.onStale = { hops += 1 }
        _ = ControlTopology(store: store, selectedTab: { _ in nil }, cache: cache, scope: ControlAppFactScope())
        _ = cache.tabTitles.titles(store.workspaces) { model in [model.name: model.name] }
        await Self.drain()
        hops = 0

        for model in store.workspaces { model.name = model.name + "!" }
        await Self.drain()
        #expect(hops == 1, "\(hops) onStale hops for entry and title marks of one burst (want 1)")
    }
}
