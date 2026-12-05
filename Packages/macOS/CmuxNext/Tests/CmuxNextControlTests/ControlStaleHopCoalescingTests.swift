@testable import CmuxNextControl
import CmuxNextDaemon
import Foundation
import Testing

/// Field hang d29608eff0 (cmuxterm-hq#47571): 2.1 to 2.3 s of main thread in `ControlSnapshotPublisher.publishNow`,
/// reached from the title cache's stale hop. Every stale workspace entry, memo and chat title queued its own
/// main-actor hop, so one daemon batch that touched K workspaces queued 2K hops; with a CLI read waiting on its
/// write barrier each hop ran a whole publish, and the main queue drained them in one go.
///
/// Any number of stale marks before the hop runs now share one hop: one publish per batch, whatever its size.
@MainActor @Suite(.serialized)
struct ControlStaleHopCoalescingTests {
    private static let count: UInt64 = 400

    private static func store() -> DaemonStore {
        let store = DaemonStore()
        _ = store.apply(.connected(DaemonIdentity(generation: "boot"), generationChanged: true))
        store.apply(snapshot: DaemonTree(workspaces: (1...count).map { id in
            let pane = PaneSnapshot(id: PaneID(rawValue: id), tabs: [TabSnapshot(surface: SurfaceID(rawValue: id), title: "t\(id)")])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(PaneID(rawValue: id)), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: nil, name: "w\(id)", screens: [screen])
        }))
        return store
    }

    /// What a publish reads through the cache: the topology and the chat titles of every workspace.
    private static func publish(_ store: DaemonStore, _ cache: ControlWorkspaceInfoCache) {
        _ = ControlTopology(store: store, selectedTab: { _ in nil }, cache: cache, scope: ControlAppFactScope(shown: []))
        _ = cache.tabTitles.titles({ store.workspaces }) { workspace in
            var titles: [String: String] = [:]
            for screen in workspace.screens { for pane in screen.panes { for tab in pane.tabs { titles[tab.id] = tab.titleText } } }
            return titles
        }
    }

    private static func drain() async {
        for _ in 0..<20 { await Task.yield() }
    }

    /// One batch that renames a tab in every workspace runs one stale hop, so one publish, not one per workspace.
    @Test func oneBatchTouchingEveryWorkspaceRunsOnePublish() async {
        let store = Self.store()
        let cache = ControlWorkspaceInfoCache()
        final class Counter { var publishes = 0 }
        let counter = Counter()
        // As the publisher's `modelChanged` with a CLI read waiting: each hop publishes now.
        cache.onStale = { [counter] in
            counter.publishes += 1
            Self.publish(store, cache)
        }
        Self.publish(store, cache)
        await Self.drain()
        counter.publishes = 0

        let started = ContinuousClock.now
        for id in 1...Self.count { store.apply(.titleChanged(surface: SurfaceID(rawValue: id), title: "renamed \(id)")) }
        await Self.drain()
        let elapsed = ContinuousClock.now - started
        print("stale-hop coalescing: \(Self.count) workspaces renamed in one batch: \(counter.publishes) publishes, \(elapsed)")
        #expect(counter.publishes == 1, "\(counter.publishes) publishes for one batch touching \(Self.count) workspaces (want 1)")

        // The publish saw every rename, and a later change still schedules the next one.
        let topology = ControlTopology(store: store, selectedTab: { _ in nil }, cache: cache, scope: ControlAppFactScope(shown: []))
        #expect(topology == ControlTopology(store: store, selectedTab: { _ in nil }))
        store.apply(.titleChanged(surface: SurfaceID(rawValue: 1), title: "again"))
        await Self.drain()
        #expect(counter.publishes == 2, "a change after the publish ran \(counter.publishes - 1) more publishes (want 1)")
    }
}
