import Testing
@testable import CmuxMobileWorkspaces

#if os(iOS)
/// The Agent Chats list's line over its kept rows (redundant-UI audit shell-06): a plain reread of
/// the first page shows nothing ("Updating…" over rows that were already right was a top spinner
/// on a list, and the Mac's list shows none); a connection that stays down past the quiet bound
/// says "Reconnecting to your Mac…", and past the give-up bound "Can't reach your Mac. Showing
/// chats from earlier." (both kept by Aziz, I37).
@MainActor @Suite struct AgentChatsQuietRereadTests {
    @Test func aRereadShowsNoLine() {
        #expect(AgentChatsList.statusRow(refreshing: true, reconnecting: false, stale: false) == nil)
        #expect(AgentChatsList.statusRow(refreshing: false, reconnecting: false, stale: false) == nil)
    }

    @Test func reconnectingStillSaysSo() {
        #expect(AgentChatsList.statusRow(refreshing: false, reconnecting: true, stale: false) == .reconnecting)
        #expect(AgentChatsList.statusRow(refreshing: true, reconnecting: true, stale: false) == .reconnecting)
    }

    @Test func rowsFromEarlierStillSaySo() {
        #expect(AgentChatsList.statusRow(refreshing: false, reconnecting: true, stale: true) == .stale)
        #expect(AgentChatsList.statusRow(refreshing: true, reconnecting: false, stale: true) == .stale)
    }
}
#endif
