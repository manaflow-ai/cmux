import CmuxNextDaemonService

/// Mark Tab Unread on a read agent chat: the chat's own mark keeps it unread
/// until it is shown again (cx-ncc.78); when that refuses, the tab's daemon
/// mark (`tab-mark-unread-v1`, ``TabUnreadMark``) runs instead, so the run
/// never ends in "not available". Only when both refuse does it throw (the
/// daemon's reason).
@MainActor
struct AgentChatMarkUnread {
    let agent: @MainActor () async -> Bool
    let daemon: @MainActor () throws -> Void

    func run() async throws {
        if await agent() { return }
        try daemon()
    }
}
