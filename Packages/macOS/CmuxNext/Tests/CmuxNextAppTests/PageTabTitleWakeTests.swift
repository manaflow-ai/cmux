import AppKit
import CmuxNextBridge
import CmuxNextLayout
import Foundation
import Observation
import os
import Testing
@testable import CmuxNextApp
@testable import CmuxNextControl
@testable import CmuxNextDaemon
@testable import CmuxNextDiff

/// A store page tab's title is read under observation by its sidebar row and by the control snapshot (Search Tabs),
/// which compute again only when something they read changes. Two diff tab titles changed with no observable write:
/// a restored tab's first show gives it its key (the title goes from the page's name to the repository's), and an
/// open of a new chat patch shows it in the window's patch tab (the title goes to the new patch's folder). Both rows
/// kept the old title until another change woke them. Each now wakes once, and only for its own tab.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct PageTabTitleWakeTests {
    init() { _ = NSApplication.shared }

    /// The title `titles` gives `tab`, read as a row reads it; `wakes` counts the one wake of that read.
    static func watch(_ titles: TabTitleResolver, _ tab: TabModel, _ wakes: OSAllocatedUnfairLock<Int>) -> String {
        withObservationTracking { titles.title(tab) } onChange: { wakes.withLock { $0 += 1 } }
    }

    /// A diff service whose tabs need no sidecar (a test process has none) and keep their recents in a folder of
    /// their own.
    static func diffPages(_ services: AppServices) -> DiffPageService {
        let root = FileManager.default.temporaryDirectory.appending(path: "page-tab-title-\(UUID().uuidString)")
        return DiffPageService(services: services, runtime: DiffPageRuntime(root: root, sidecar: .some(nil)),
                               recents: DiffRecents(url: root.appending(path: "recents.json")))
    }

    @Test func aRestoredDiffTabsRowWakesOnceAtItsFirstShowAndNamesItsRepository() throws {
        let services = AppServices(environment: AppEnvironment.current([:]))
        let pages = services.pages, diff = Self.diffPages(services)
        pages.register(diff)
        let store = DaemonStore()
        var restored = TabSnapshot(surface: 1, kind: .conversation, title: "about:blank")
        restored.conversation = ConversationTabRef(page: InternalPageID.diff.rawValue, route: "/tmp/restored-repository")
        let other = TabSnapshot(surface: 2, kind: .pty, title: "Terminal")
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [restored, other])])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        let tab = try #require(store.tab(surface: 1))
        let titles = TabTitleResolver(pages: pages)
        let wakes = OSAllocatedUnfairLock(initialState: 0)
        #expect(Self.watch(titles, tab, wakes) == DiffPageStrings.tabTitle, "fixture: before its first show the tab has the page's name")

        let view = try #require(pages.view(forStoreTab: tab, in: store, local: true, window: nil))
        defer { diff.tabClosed(view.key) }
        #expect(wakes.withLock { $0 } == 1, "the row of the restored tab did not wake at its first show")
        #expect(Self.watch(titles, tab, wakes) == "restored-repository")

        // A retitle of another page tab wakes no reader of this one.
        services.retitlePageTab(LocalPageTab.makeKey(.diff))
        #expect(wakes.withLock { $0 } == 1, "another tab's retitle woke this row")
    }

    @Test func anOpenOfANewChatPatchWakesThePatchTabsRowOnceWithTheNewName() async throws {
        let services = AppServices(environment: AppEnvironment.current([:]))
        services.windows.ordersWindowsIn = false
        let store = services.daemon.store
        let identity = DaemonIdentity(capabilities: ["page-tabs-v1", "page-tab-route-v1"], generation: "page-tab-title")
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        func tree(_ tabs: [TabSnapshot]) -> DaemonTree {
            DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: "patch-tab-title", name: "Patch", screens: [
                ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: tabs)]),
            ])])
        }
        store.apply(snapshot: tree([TabSnapshot(surface: 1, title: "Terminal")]))
        services.windows.registry.provisional["patch-tab-title-window"] = ["patch-tab-title"]
        let window = services.windows.makeController(for: WindowRegistry.Window(id: "patch-tab-title-window"))
        defer { window.teardown(); window.window?.close() }
        services.windows.select("patch-tab-title", in: window.state)
        window.showWorkspace(requested: window.state.workspaceID)
        let pane = try #require(window.focusedPane)
        let diff = Self.diffPages(services)
        services.pages.register(diff)
        services.pages.createStoreTab = { _, _, _, _, _, _ in (PageTabCreated(key: "patch-tab", surface: 80), nil) }

        let patch = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1 +1 @@\n-a\n+b\n"
        let key = diff.open(chatPatch: DiffChatPatch(text: patch, folder: "/Users/me/first-notes"), in: pane, focus: false)
        defer { diff.tabClosed(key) }
        try await PasswordManagerRouteTests.until({ services.pages.storeKey(of: "patch-tab") == key })
        var shown = TabSnapshot(surface: 80, tabResourceID: "patch-tab", kind: .conversation, title: "Diff")
        shown.conversation = ConversationTabRef(page: InternalPageID.diff.rawValue)
        store.apply(snapshot: tree([TabSnapshot(surface: 1, title: "Terminal"), shown]))
        for _ in 0..<8 { await Task.yield() } // the page tab store hears the provisional tab go
        let tab = try #require(store.tab(surface: 80))
        let titles = TabTitleResolver(pages: services.pages)
        let wakes = OSAllocatedUnfairLock(initialState: 0)
        #expect(Self.watch(titles, tab, wakes) == "first-notes", "fixture: the patch tab is named for its folder")

        for _ in 0..<8 { await Task.yield() }
        #expect(wakes.withLock { $0 } == 0, "fixture: the row woke before the new patch")
        let again = diff.open(chatPatch: DiffChatPatch(text: patch + "\n", folder: "/Users/me/second-notes"), in: pane, focus: false)
        #expect(again == key, "fixture: the window's patch tab took the new patch")
        #expect(wakes.withLock { $0 } == 1, "the patch tab's row did not wake for the new patch")
        #expect(Self.watch(titles, tab, wakes) == "second-notes")
    }

    /// Search Tabs and `tabs.search` read the control snapshot, which is built again only when something it read
    /// changed. A diff tab that opens another repository marks it stale, and the next read lists the new name.
    @Test func aRetitledPageTabMarksTheControlSnapshotStaleAndTheNextReadNamesIt() async throws {
        let services = AppServices(environment: AppEnvironment.current([:]))
        let pages = services.pages, diff = Self.diffPages(services)
        pages.register(diff)
        let store = services.daemon.store
        var restored = TabSnapshot(surface: 1, tabResourceID: "restored-diff", kind: .conversation, title: "about:blank")
        restored.conversation = ConversationTabRef(page: InternalPageID.diff.rawValue, route: "/tmp/first-repository")
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [restored])])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        let tab = try #require(store.tab(surface: 1))
        let view = try #require(pages.view(forStoreTab: tab, in: store, local: true, window: nil))
        defer { diff.tabClosed(view.key) }
        let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                   executor: ControlSnapshotLazyPublishTests.Executor(), configuration: .init(requestDeadline: .seconds(30)),
                                   frameSource: ControlSnapshotLazyPublishTests.SoonFrames())
        let publisher = ControlSnapshotPublisher(router: router, services: services, frames: ControlSnapshotLazyPublishTests.SoonFrames(),
                                                 notifications: NotificationCenter())
        publisher.start()
        defer { publisher.stop() }
        let titles = { router.snapshots.current.topology.workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).map(\.title) }
        _ = await router.snapshots.fresh()
        #expect(titles().contains("first-repository"), "fixture: the snapshot names the shown diff tab's repository: \(titles())")
        #expect(!router.snapshots.isStale)

        DiffTabHost(service: diff, key: view.key).opened(DiffRepository(root: "/tmp/second-repository", branch: nil, base: nil), source: .default)
        for _ in 0..<8 { await Task.yield() }
        #expect(router.snapshots.isStale, "the diff tab's new title left the control snapshot current")
        _ = await router.snapshots.fresh()
        #expect(titles().contains("second-repository"), "the next read named the old repository: \(titles())")
    }

    /// The cells go with their tabs: a key's cell when its last tab id leaves it, a tab id's cell (a tab that closed
    /// before its first show) once its record is gone.
    @Test func theTitleCellsGoWithTheirTabs() {
        let keys = StoreTabKeys(leastSweep: 4)
        final class Record {}
        for round in 0..<50 {
            let record = Record()
            _ = keys.observedKey(of: "unshown-\(round)", owner: record)
        }
        #expect(keys.cellCount <= 8, "\(keys.cellCount) cells for 50 closed tabs that never showed")

        let shown = Record()
        keys["tab"] = "key"
        #expect(keys.observedKey(of: "tab", owner: shown) == "key")
        let before = keys.cellCount
        keys.removeValue(forKey: "tab")
        #expect(keys.cellCount == before - 1, "the key's cell stayed after its tab closed")
    }
}
