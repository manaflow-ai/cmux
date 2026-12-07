import AppKit
@testable import CmuxNextApp
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextLayout
@testable import CmuxNextSidebar
import Foundation
import Testing

/// What wakes the band's pass (`SidebarSectionsPass`) and what one run of it walks, counted at 200 and 2,000
/// workspaces. In a NIGHTLY with 1,451 workspaces and about 200 working agents the pass ran 141 to 225 times a minute
/// (293 to 385 ms) while the band's structure did not change. What wakes it is a value the band shows: the unread
/// count, or a pinned workspace. A workspace the band does not name never does, so a run is not the session's cost.
extension NewWindowSidebarFirstFrameTests {
    private static let passSite = "CmuxNextSidebar/SidebarSectionsPass"

    /// The session of ``tree(name:)`` with `count` more workspaces that the band does not name: workspace `w` is
    /// resource `ws_<w>`, key `k-<w>`, with one terminal on surface `100 + w`.
    private static func tree(unpinned count: Int) -> DaemonTree {
        var tree = Self.tree(name: "Build")
        tree.workspaces += (1...count).map { workspace -> WorkspaceSnapshot in
            let id = UInt64(100 + workspace)
            let tab = TabSnapshot(surface: SurfaceID(rawValue: id), title: "shell \(workspace)")
            let screen = ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(PaneID(rawValue: id)),
                                        panes: [PaneSnapshot(id: PaneID(rawValue: id), tabs: [tab])])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: WorkspaceKey(rawValue: "k-\(workspace)"),
                                     resourceID: ResourceID(rawValue: "ws_\(workspace)"), name: "w\(workspace)", screens: [screen])
        }
        return tree
    }

    /// The pass's wakes inside `change` (will-sets in the change's turn), then the main actor drained.
    private static func passWakes(_ change: @MainActor () -> Void) async -> Int {
        let wakes = ObservationWakes()
        ObservationWakes.$current.withValue(wakes) { change() }
        await LargeSessionFixture.drainMain()
        return wakes.bySite.filter { $0.key.hasPrefix(passSite) }.values.reduce(0, +)
    }

    @Test(.timeLimit(.minutes(3)), arguments: [200, 2_000])
    func aWorkspaceTheBandDoesNotNameNeverWakesThePass(workspaces count: Int) async throws {
        let services = try Self.app()
        let store = services.machines.local.store
        store.apply(snapshot: Self.tree(unpinned: count))
        try #require(store.workspaces.count == count + 1)
        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"pass-cost","workspace_key":"pass-cost-home"}"#.utf8))
        let state = WindowState(record: record)
        services.windows.registry.provisional[state.id] = ["k-open"]
        let bridge = SidebarBridge(services: services, state: state)
        defer { bridge.teardown() }
        try #require(bridge.sectionsPass != nil, "the sidebar has no pass for its band items")
        try #require(bridge.model.itemInfo[Self.open.id]?.title == "Build", "fixture: the open workspace's pin does not draw its name")
        await LargeSessionFixture.drainMain()

        // 1. Workspaces the band does not name, each in turn: a rename, new words in a terminal's title, a
        //    notification that is already read. None is a value the band shows.
        var renamed = 0, titled = 0, read = 0
        for workspace in stride(from: 1, through: count, by: max(1, count / 20)) {
            let other = try #require(store.workspaces.first { $0.resourceID?.rawValue == "ws_\(workspace)" })
            let tab = try #require(other.screens.flatMap(\.panes).flatMap(\.tabs).first)
            renamed += await Self.passWakes { other.name = "renamed \(workspace)" }
            titled += await Self.passWakes {
                store.apply(LargeSessionWindowFixture.titleChanged(tab.surface, raw: "vim notes.md", text: "vim notes.md", activity: nil))
            }
            read += await Self.passWakes { tab.notification = TabNotification(notification: NotificationID(rawValue: 1), unread: false) }
        }
        print("sections-pass-cost workspaces=\(count) wakes from workspaces the band does not name: rename=\(renamed) title=\(titled) read_notification=\(read)")
        #expect(renamed == 0, "renames of workspaces the band does not name woke the pass \(renamed) times")
        #expect(titled == 0, "titles of workspaces the band does not name woke the pass \(titled) times")
        #expect(read == 0, "read notifications woke the pass \(read) times")

        // 2. The unread count is a value the band shows: one unread notification, anywhere, wakes the pass once.
        let other = try #require(store.workspaces.first { $0.resourceID?.rawValue == "ws_\(count / 2)" })
        let tab = try #require(other.screens.flatMap(\.panes).flatMap(\.tabs).first)
        let unread = await Self.passWakes { tab.notification = TabNotification(notification: NotificationID(rawValue: 2), unread: true) }
        print("sections-pass-cost workspaces=\(count) wakes from one unread notification: \(unread)")
        #expect(unread == 1, "one unread notification woke the pass \(unread) times")

        // 3. The pinned workspace's own name wakes it, and the band draws it.
        let open = try #require(store.workspaces.first { $0.resourceID?.rawValue == "ws_open" })
        let pinned = await Self.passWakes { open.name = "Ship" }
        print("sections-pass-cost workspaces=\(count) wakes from the pinned workspace's rename: \(pinned)")
        #expect(pinned == 1, "the pinned workspace's rename woke the pass \(pinned) times")
        await LargeSessionFixture.until { bridge.model.itemInfo[Self.open.id]?.title == "Ship" }
        #expect(bridge.model.itemInfo[Self.open.id]?.title == "Ship")
    }
}
