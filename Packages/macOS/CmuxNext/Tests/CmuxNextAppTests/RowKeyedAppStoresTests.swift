import AppKit
import CmuxNextActions
import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextSidebar
import CmuxNextTabs
import Foundation
import Testing

/// The app's stores a sidebar row reads say which workspaces each write concerns, to the row changes they were made
/// with: the agent tabs' maps (`AgentTabStore`), the live pages (`TabContentCache`), the windows' claims
/// (`WindowManager`) and the icon assets (`IconAssetImages`). Each write names exactly its own, the same write again
/// names nothing, and a key that moves names both.
@MainActor @Suite(.serialized)
struct RowKeyedAppStoresTests {
    private static let machine = "this-mac"
    private static func key(_ id: String) -> AgentTabKey { AgentTabKey(machine: machine, key: id) }

    /// The agent tabs of an app whose row changes are `heard`'s.
    private static func agentTabs(_ heard: RowChangesHeard) -> AgentTabStore {
        AgentTabStore(build: nil, registry: ActionRegistry(), environment: [:], showcase: true, rows: heard.rows)
    }

    @Test func eachTabMapOfTheAgentTabsNamesItsTabsWorkspace() {
        let heard = RowChangesHeard(), tabs = Self.agentTabs(heard), a = Self.key("a")
        let seed = AgentPaneSeedSource(AgentPaneSeed(cwd: "/tmp")), store = DaemonStore()

        tabs.seeds[a] = seed
        #expect(heard.take() == [["ws:a"]], "seeds")
        tabs.seeds[a] = AgentPaneSeedSource(AgentPaneSeed(cwd: "/var"))
        #expect(heard.take().isEmpty, "seeds: a row reads only whether the tab has one")
        #expect(tabs.seeds.removeValue(forKey: a) != nil)
        #expect(heard.take() == [["ws:a"]], "seeds, taken")

        tabs.tabStores[a] = store
        #expect(heard.take() == [["ws:a"]], "tabStores")
        tabs.tabStores[a] = store
        #expect(heard.take().isEmpty, "tabStores, the same write again")

        tabs.sessions[a] = "s1"
        #expect(heard.take() == [["ws:a"]], "sessions")
        tabs.sessions[a] = "s1"
        #expect(heard.take().isEmpty, "sessions, the same write again")
        tabs.sessions[a] = "s2"
        #expect(heard.take() == [["ws:a"]], "sessions: a row reads the value")

        tabs.aliases[Self.key("provisional")] = "a"
        #expect(heard.take() == [["ws:provisional"]], "aliases")
        tabs.aliases[Self.key("provisional")] = "a"
        #expect(heard.take().isEmpty, "aliases, the same write again")

        tabs.linkedSessions.insert(a)
        #expect(heard.take() == [["ws:a"]], "linkedSessions")
        tabs.linkedSessions.insert(a)
        #expect(heard.take().isEmpty, "linkedSessions, the same write again")
        #expect(heard.alls == 0)
    }

    /// A provisional tab that becomes the store's tab moves its state from one key to the other: the count of each
    /// map stays, and both tabs' rows are named.
    @Test func aTabStateThatMovesToAnotherKeyNamesBothTabs() {
        let heard = RowChangesHeard(), tabs = Self.agentTabs(heard)
        let provisional = Self.key("provisional"), real = Self.key("real")
        tabs.seeds[provisional] = AgentPaneSeedSource(AgentPaneSeed(cwd: "/tmp"))
        tabs.tabStores[provisional] = DaemonStore()
        tabs.linkedSessions.insert(provisional)
        _ = heard.take()

        if let seed = tabs.seeds.removeValue(forKey: provisional) { tabs.seeds[real] = seed }
        #expect(heard.take() == [["ws:provisional"], ["ws:real"]], "seeds")
        if let store = tabs.tabStores.removeValue(forKey: provisional) { tabs.tabStores[real] = store }
        #expect(heard.take() == [["ws:provisional"], ["ws:real"]], "tabStores")
        if tabs.linkedSessions.remove(provisional) != nil { tabs.linkedSessions.insert(real) }
        #expect(heard.take() == [["ws:provisional"], ["ws:real"]], "linkedSessions")
        #expect((tabs.seeds.count, tabs.tabStores.count, tabs.linkedSessions.count) == (1, 1, 1))
    }

    @Test func aTabMapWriteAmongFifteenThousandTabsNamesOnlyItsOwn() {
        let heard = RowChangesHeard(), tabs = Self.agentTabs(heard), count = 15_000
        for index in 0..<count { tabs.sessions[Self.key("t\(index)")] = "s\(index)" }
        let writes = tabs.sessions.writes, named = heard.rows.named
        _ = heard.take()
        tabs.sessions[Self.key("t9000")] = "moved"
        #expect(tabs.sessions.writes == writes + 1, "a write compared more than its own key")
        #expect(heard.rows.named == named + 1)
        #expect(heard.take() == [["ws:t9000"]])
    }

    /// A new workspace's first chat is held by the workspace's handle: its row is named through the stores' own
    /// lookup of a handle (set by the wiring), one key a write.
    @Test func aFirstChatNamesTheWorkspaceOfItsHandle() throws {
        let heard = RowChangesHeard(), tabs = Self.agentTabs(heard), store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: [
            WorkspaceSnapshot(id: 1, key: nil, name: "one", screens: [ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [])])]),
            WorkspaceSnapshot(id: 2, key: nil, name: "two", screens: [ScreenSnapshot(id: 2, layout: .leaf(2), panes: [PaneSnapshot(id: 2, tabs: [])])]),
        ]))
        tabs.workspacesOfHandle = { handle in store.workspace(handle: handle).map { [$0.id] } ?? [] }
        let first = try #require(store.workspaces.first), second = try #require(store.workspaces.last)
        let seed = AgentPaneSeedSource(AgentPaneSeed(cwd: "/tmp"))

        tabs.firstChats[first.handle] = seed
        #expect(heard.take() == [[first.id]])
        tabs.firstChats[first.handle] = seed
        #expect(heard.take().isEmpty, "the same write again named a row")
        if let moved = tabs.firstChats.removeValue(forKey: first.handle) { tabs.firstChats[second.handle] = moved }
        #expect(heard.take() == [[first.id], [second.id]], "a first chat that moved to another workspace names both")
        #expect(tabs.firstChats.count == 1)
    }

    @Test func aReplacedDraftStoreSaysEveryRowOnce() {
        let heard = RowChangesHeard(), tabs = Self.agentTabs(heard)
        let drafts = AgentUnsentDrafts(file: nil, files: AgentPaneStateFiles())
        tabs.unsentDrafts = drafts
        #expect(heard.alls == 1)
        tabs.unsentDrafts = drafts
        #expect(heard.alls == 1, "the same draft store again said every row")
    }

    @Test func aLivePageThatCameOrWentNamesItsTab() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:])), cache = services.cache
        let heard = RowChangesHeard(cache.rows)
        func entry() -> BrowserEntry {
            BrowserEntry(tab: MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com/"))))
        }
        let first = entry(), second = entry()
        defer { first.close(); second.close() }

        cache.browsers["a"] = first
        #expect(heard.take() == [["ws:a"]])
        #expect(cache.pageInstalls.generation(of: "a") == 1)
        cache.browsers["a"] = second
        #expect(heard.take().isEmpty, "an entry put in place of another is named by its install's bump, not by the map")
        if let moved = cache.browsers.removeValue(forKey: "a") { cache.browsers["b"] = moved }
        #expect(heard.take() == [["ws:a"], ["ws:b"]], "a page that moved to another tab names both tabs")
        #expect(cache.browsers.count == 1)
        cache.browsers["b"] = nil
        #expect(heard.take() == [["ws:b"]])
        cache.browsers["b"] = nil
        #expect(heard.take().isEmpty, "the same write again named a row")

        let writes = cache.browsers.writes
        cache.pageInstalls.bump(["c"])
        #expect(heard.take() == [["ws:c"]], "a page install names its tab from the counter itself")
        #expect(cache.browsers.writes == writes)
    }

    @Test func aWindowsClaimNamesTheWorkspacesWhoseClaimDiffers() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:])), windows = services.windows
        let heard = RowChangesHeard(services.rowChanges)

        windows.claims.pending["w1"] = "window-1"
        #expect(heard.take() == [["w1"]])
        windows.claims.pending["w1"] = "window-1"
        #expect(heard.take().isEmpty, "the same write again named a row")
        windows.claims.quiet.insert("w1")
        #expect(heard.take().isEmpty, "a row does not read whether a claim is quiet")
        windows.claims.pending["w1"] = "window-2"
        #expect(heard.take() == [["w1"]], "a row reads the claiming window's kind")
        windows.claims.pending = ["w2": "window-2"]
        #expect(heard.take() == [["w1", "w2"]], "a claim that moved to another workspace names both, in one report")
        let released = windows.claims.release(failed: "w2", listed: false)
        #expect(released)
        #expect(heard.take() == [["w2"]])
        #expect(heard.alls == 0)
    }

    @Test func aLandedIconAssetSaysEveryRowOnce() throws {
        let heard = RowChangesHeard(), images = IconAssetImages(rows: heard.rows)
        let svg = Data(##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><path d="M0 0h16v16H0z" fill="#2a2"></path></svg>"##.utf8)
        let image = SidebarFavicon(try #require(IconAssetImages.decode(svg, mediaType: "image/svg+xml")))
        let icon = "svg:sha256-" + String(repeating: "a", count: 64)
        images.landed(icon, image)
        #expect(heard.alls == 1)
        #expect(heard.rows.alls == ["IconAssetImages.images": 1])
        images.landed(icon, image)
        #expect(heard.alls == 1, "an asset that landed before said every row again")
        #expect(heard.take().isEmpty)
    }
}
