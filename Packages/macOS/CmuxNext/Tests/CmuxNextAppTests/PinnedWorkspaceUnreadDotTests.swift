import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextSidebar
import Testing

/// https://github.com/manaflow-ai/cmux/issues/74457 (Austin, 2026-12-04): "pinned workspaces don't seem to get notification
/// dots at all". A pinned workspace leaves the list for a band item (`SidebarWorkspaceItems`), which mapped its row with
/// no unread state, so a chat that finished there showed no blue dot. Pinned, it shows the dot its list row shows, and
/// `notifications.attention.showOnSidebar` off hides both.
@MainActor @Suite(.serialized)
struct PinnedWorkspaceUnreadDotTests {
    /// A workspace whose one tab, an agent chat, holds an unread "finished" notification (`unread`) or none.
    private static func workspace(unread: Bool) throws -> WorkspaceModel {
        let store = DaemonStore()
        var chat = TabSnapshot(surface: SurfaceID(rawValue: 1), kind: .conversation, cwd: nil)
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:pinned", session: "pinned-s1", harness: "claude"))
        if unread { chat.notification = TabNotification(notification: NotificationID(rawValue: 9), unread: true, level: .info, source: "agent") }
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, focusedAt: 1, tabs: [chat])])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "Pinned chat", screens: [screen])]))
        return try #require(store.workspaces.first)
    }

    @Test func aPinnedWorkspaceShowsTheUnreadDotItsListRowShows() throws {
        let design = DesignSettings.shared
        let before = design.attention
        defer { design.attention = before }
        design.attention = AttentionSettings()
        let unread = try Self.workspace(unread: true)
        #expect(SidebarMapping.shared.row(unread, machine: .local).unread.isUnread, "the fixture's list row shows no dot")
        #expect(SidebarWorkspaceItems.workspaceInfo(unread, machine: .local).unreadDot,
                "a pinned workspace with an unread finished chat shows no dot")
        #expect(!SidebarWorkspaceItems.workspaceInfo(try Self.workspace(unread: false), machine: .local).unreadDot,
                "a pinned workspace with nothing unread shows a dot")
        design.attention.showsOnSidebar = false
        #expect(!SidebarWorkspaceItems.workspaceInfo(unread, machine: .local).unreadDot,
                "with showOnSidebar off, a pinned workspace still shows its dot")
    }
}
