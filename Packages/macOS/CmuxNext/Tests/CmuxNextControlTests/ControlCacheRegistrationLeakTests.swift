@testable import CmuxNextCompat
@testable import CmuxNextControl
import CmuxNextDaemon
import Testing

/// The control snapshot's cache kept a tracking per workspace entry and per memo, and dropped neither's registration:
/// a memo re-keyed (each sidebar group fold moves the sections revision in a window's key) armed a new tracking beside
/// the old one, and a closed workspace's entry left its tracking in every registrar its build read. Neither old one
/// fired again (nothing it read changes), so each fold and each closed workspace added one registration for good
/// (a bench app crashed at 19.8 GB virtual growing a registrar's dictionary).
@MainActor @Suite(.serialized)
struct ControlCacheRegistrationLeakTests {
    private static func store(_ count: UInt64) -> DaemonStore {
        let store = DaemonStore()
        _ = store.apply(.connected(DaemonIdentity(generation: "boot"), generationChanged: true))
        apply(store, count)
        return store
    }

    private static func apply(_ store: DaemonStore, _ count: UInt64) {
        store.apply(snapshot: DaemonTree(workspaces: (1...count).map { id in
            let pane = PaneSnapshot(id: PaneID(rawValue: id), tabs: [TabSnapshot(surface: SurfaceID(rawValue: id), title: "t\(id)")])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(PaneID(rawValue: id)), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: nil, name: "w\(id)", screens: [screen])
        }))
    }

    /// 1,000 re-keys of one memo (1,000 group folds) leave one registration, not 1,000.
    @Test func aReKeyedMemoKeepsOneRegistration() {
        let store = Self.store(50)
        let cache = ControlWorkspaceInfoCache()
        let count = CancellableTracking.Count()
        CancellableTracking.Count.$current.withValue(count) {
            for fold in 0..<1_000 {
                _ = cache.memo("window", key: fold) { store.workspaces.count }
            }
        }
        print("control memo: 1,000 re-keys, armed registrations \(cache.armedRegistrations), live registrations \(count.live)")
        #expect(cache.armedRegistrations == 1)
        #expect(count.live == 1, "\(count.live) registrations of re-keyed memos are still live")
    }

    /// Closing workspaces drops their entries' registrations.
    @Test func closedWorkspacesLeaveNoRegistration() {
        let store = Self.store(200)
        let cache = ControlWorkspaceInfoCache()
        let count = CancellableTracking.Count()
        let (open, closed) = CancellableTracking.Count.$current.withValue(count) { () -> (Int, Int) in
            _ = ControlTopology(store: store, selectedTab: { _ in nil }, cache: cache, scope: ControlAppFactScope(shown: []))
            let open = count.live
            Self.apply(store, 100)
            _ = ControlTopology(store: store, selectedTab: { _ in nil }, cache: cache, scope: ControlAppFactScope(shown: []))
            return (open, count.live)
        }
        print("control entries: 100 of 200 workspaces closed, live registrations \(open) -> \(closed)")
        #expect(open - closed >= 100, "closing 100 workspaces dropped \(open - closed) registrations")
    }
}
