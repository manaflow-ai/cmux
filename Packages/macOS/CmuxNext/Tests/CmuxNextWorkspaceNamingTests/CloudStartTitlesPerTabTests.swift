import CmuxNextBridge
@testable import CmuxNextDaemon
import Observation
import Testing

/// hang-watch ca1a7635cf (Leo's NIGHTLY, 4.1 s and 4.3 s main-thread hangs): every agent tab's title reads
/// ``AgentCloudStartTitles`` (`TabTitleResolver.untitled`), and the store kept its tabs in whole dictionaries and sets,
/// so one Cloud Send (``AgentCloudStartTitles/begin(_:task:untitled:)`` rewrites them) re-ran every tab's title in
/// every workspace's control cache. A tab's reads now observe its own entry: a start of another tab re-runs none of them.
@MainActor
struct CloudStartTitlesPerTabTests {
    private final class Fired: @unchecked Sendable { var count = 0 }

    /// Two agent tabs with resource ids, in one workspace.
    private static func tabs(_ store: DaemonStore) throws -> (TabModel, TabModel) {
        func page(_ surface: UInt64) -> TabSnapshot {
            var page = TabSnapshot(surface: SurfaceID(rawValue: surface), kind: .conversation, title: "about:blank", url: "about:blank")
            page.tabResourceID = ResourceID(rawValue: "tab_\(surface)")
            page.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:per-tab", session: nil, harness: "claude"))
            return page
        }
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [page(1), page(2)])])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 6, key: nil, name: "workspace-6", screens: [screen])]))
        let tabs = try #require(store.workspaces.first?.screens.first?.panes.first?.tabs)
        try #require(tabs.count == 2)
        return (tabs[0], tabs[1])
    }

    private static func fires(_ read: @escaping @MainActor () -> Void) -> Fired {
        let fired = Fired()
        withObservationTracking { read() } onChange: { fired.count += 1 }
        return fired
    }

    @Test func aStartOfOneTabReRunsNoOtherStartingTabsTitle() throws {
        let store = DaemonStore(), titles = AgentCloudStartTitles()
        let (a, b) = try Self.tabs(store)
        titles.begin(b, task: "Fix the login test", untitled: "Agent")
        let fired = Self.fires { _ = titles.title(of: b); _ = titles.inPlaceTitle(of: b); _ = titles.sentToCloud(b) }

        titles.begin(a, task: "Write the release notes", untitled: "Agent")
        titles.opened(a)
        titles.end(a)
        #expect(fired.count == 0, "a start of tab A re-ran tab B's title")
        #expect(titles.title(of: b) == "Fix the login test" && titles.sentToCloud(b))

        titles.end(b)
        #expect(fired.count == 1, "B's own end re-runs its title")
        #expect(titles.title(of: b) == nil)
    }

    /// A tab with no start of its own (every other agent tab) is not re-run by a start's writes that add no tab: a retried
    /// Send of the same tab, a second Send gesture, a handed title rewritten.
    @Test func aRetriedStartReRunsNoTabWithoutOne() throws {
        let store = DaemonStore(), titles = AgentCloudStartTitles()
        let (a, b) = try Self.tabs(store)
        titles.sending(a)
        titles.begin(a, task: "Fix the login test", untitled: "Agent")
        let fired = Self.fires { _ = titles.title(of: b); _ = titles.inPlaceTitle(of: b); _ = titles.sentToCloud(b) }

        titles.sending(a)
        titles.begin(a, task: "Fix the login test, again", untitled: "Agent")
        #expect(fired.count == 0, "a retried start of tab A re-ran tab B's title")
        #expect(titles.title(of: a) == "Fix the login test, again" && titles.title(of: b) == nil)
    }
}
