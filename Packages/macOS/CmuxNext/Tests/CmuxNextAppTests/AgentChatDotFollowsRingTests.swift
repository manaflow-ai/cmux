import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextDesignTokens
import Testing

/// https://github.com/manaflow-ai/cmux/issues/66105: a finished agent chat's dot is its tab's
/// notification, the one its pane's ring draws for and the person dismisses. acpmux's `done`
/// (a turn that ended unread) is no dot of its own: alone it drew a sidebar dot with no ring
/// to dismiss, went when the person entered the workspace before the tab's dot did, and stayed
/// while the next turn ran. The workspace row and the tab show a dot only when the tab does.
@MainActor
struct AgentChatDotFollowsRingTests {
    static let session = "s-66105"
    static let host = "install:66105"

    /// The turn store of this Mac's acpmux, whose host the chat tabs name: a store reads a tab's
    /// session as this Mac's only when its host is the store's `localHost` (#46657).
    static func turns() -> AgentTurnStateStore {
        let turns = AgentTurnStateStore()
        turns.localHost = host
        return turns
    }

    static func chatTab(notification unread: Bool?) -> TabModel {
        var snapshot = TabSnapshot(surface: SurfaceID(rawValue: 1), kind: .conversation, cwd: nil)
        snapshot.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: host, session: session, harness: "claude"))
        if let unread {
            snapshot.notification = TabNotification(notification: NotificationID(rawValue: 7), unread: unread, level: .info, source: "agent")
        }
        return TabModel(snapshot)
    }

    @Test func aDoneTurnWithoutItsNotificationShowsNoDot() {
        let turns = Self.turns()
        let mapping = StatusMapping(turns: turns, seen: ProgramStatusSeenStore())
        turns.setState(.done, session: Self.session)
        let tab = Self.chatTab(notification: nil)
        #expect(mapping.visibleTurn(tab) == .done, "acpmux says the turn ended unread")
        #expect(!tab.showsUnread, "no notification: the tab draws no dot and its pane no ring")
        #expect(mapping.summary(tabs: [tab]).state == .idle, "so the workspace row draws no dot either")
        #expect(mapping.outcome(tab) == nil, "and the tab no done badge")
    }

    @Test func theRowDotIsTheTabDotAndClearsWithIt() {
        let turns = Self.turns()
        let mapping = StatusMapping(turns: turns, seen: ProgramStatusSeenStore())
        turns.setState(.done, session: Self.session)
        let unread = Self.chatTab(notification: true)
        #expect(unread.showsUnread, "the finished notification draws the tab's dot and the ring")
        // The row's dot is the workspace's unread count of such tabs (`WorkspaceModel.unreadCount`).
        let read = Self.chatTab(notification: false)
        #expect(!read.showsUnread, "dismissing the ring reads it: the tab's dot goes")
        #expect(mapping.summary(tabs: [read]).state == .idle, "and the row keeps no dot of acpmux's own")
    }

    @Test func aChatWhoseNextTurnRunsShowsWorkingNotFinished() {
        let turns = Self.turns()
        let mapping = StatusMapping(turns: turns, seen: ProgramStatusSeenStore())
        turns.setState(.working, session: Self.session)
        let tab = Self.chatTab(notification: nil)
        #expect(mapping.summary(tabs: [tab]).state.isWorking)
        #expect(mapping.summary(tabs: [tab]).state != .success)
    }
}
