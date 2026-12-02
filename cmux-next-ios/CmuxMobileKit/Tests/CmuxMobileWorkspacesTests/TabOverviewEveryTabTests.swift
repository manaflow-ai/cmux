import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

#if os(iOS)
import CmuxMobileAgentChat

/// The tab overview lists every tab the workspace has: agent chats, terminals and browsers. #56982
/// hid browsers (and simulator screens) behind a pane filter by default; Aziz, the iOS owner, asked
/// for it to be taken back (FlowSuite regression 19). `ws-cmux` (mock) lists t-claude (agent),
/// t-zsh (terminal) and t-docs (browser).
@MainActor @Suite(.serialized) struct TabOverviewEveryTabTests {
    static func source() -> WorkspaceTabsSource {
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", sessions: AgentSessionDirectory(), clock: GridTestClock())
        source.opened()
        return source
    }

    @Test func theOverviewListsEveryTabBrowsersIncluded() throws {
        let source = Self.source()
        let listed = try #require(source.workspace?.tabs.map(\.id))
        #expect(source.tabs.map(\.id) == listed)
        #expect(source.tabs.map(\.id) == ["t-claude", "t-zsh", "t-docs"])
    }

    /// A phone that picked Agents only under #56982 kept that choice in its defaults; after the
    /// update nothing reads it, so the grid still shows every tab.
    @Test func aChoiceTheOldFilterSavedHidesNothing() {
        let key = "cmux.mobile.overview.paneFilter"
        UserDefaults.standard.set("agents", forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        #expect(Self.source().tabs.map(\.id) == ["t-claude", "t-zsh", "t-docs"])
    }
}
#endif
