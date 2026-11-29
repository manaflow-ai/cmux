@testable import CmuxNextAgentPane
@testable import CmuxNextDaemon
import Testing

/// A split's New Tab page lists the workspace's tabs to move into its pane (cx-jfo7). A page tab
/// (Todo, Settings) is no place, as in the bar's tab rows: it was listed as "Todo" with its
/// agent-home folder as a `file://` path.
@MainActor
struct NewTabOpenTabsListTests {
    private static let home = "/Users/you"
    private static var surface: UInt64 = 10_000

    private static func tab(_ kind: TabKind, title: String, url: String? = nil, cwd: String? = nil,
                            conversation: ConversationTabRef? = nil) -> TabModel {
        surface += 1
        var snapshot = TabSnapshot(surface: SurfaceID(rawValue: surface), kind: kind, title: title, url: url, cwd: cwd)
        snapshot.conversation = conversation
        return TabModel(snapshot)
    }

    @Test func pageTabsAndNewTabPagesAreNotListed() {
        let todo = Self.tab(.conversation, title: "Todo", cwd: "file:///Users/you/Library/Application%20Support/cmux-next/agent-home/w1",
                            conversation: ConversationTabRef(page: "workspace-todo", route: "w1"))
        let settings = Self.tab(.conversation, title: "Settings", conversation: ConversationTabRef(page: "settings"))
        let newTabPage = Self.tab(.conversation, title: "about:blank")
        let docs = Self.tab(.browser, title: "Vite Guide", url: "https://vite.dev/guide/")
        let shell = Self.tab(.pty, title: "cargo build", cwd: Self.home + "/src/cmux")
        let rows = NewTabPlaces(home: Self.home).openTabs([todo, settings, newTabPage, docs, shell],
                                                          isAgent: { $0 == newTabPage.id }, isNewTabPage: { $0 == newTabPage.id }, icon: { _ in nil })
        #expect(rows.map { "\($0.kind.rawValue) \($0.title) · \($0.detail ?? "-")" } == [
            "browser Vite Guide · vite.dev/guide",
            "terminal cargo build · ~/src/cmux",
        ])
    }
}
