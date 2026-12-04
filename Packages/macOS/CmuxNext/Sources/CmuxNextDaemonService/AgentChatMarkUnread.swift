
/// Mark Tab Unread on a read agent chat: acpmux keeps the chat unread until
/// it is shown again (`_acpmux/markUnread`, cx-ncc.78); an acpmux that
/// refuses (an older one) falls back to the tab's daemon mark
/// (`tab-mark-unread-v1`, ``TabUnreadMark``), so the run never ends in "not
/// available". Only when both refuse does it throw (the daemon's reason).
@MainActor
public struct AgentChatMarkUnread {
    public let acpmux: @MainActor () async -> Bool
    public let daemon: @MainActor () throws -> Void

    public init(acpmux: @escaping @MainActor () async -> Bool, daemon: @escaping @MainActor () throws -> Void) {
        self.acpmux = acpmux
        self.daemon = daemon
    }

    public func run() async throws {
        if await acpmux() { return }
        try daemon()
    }
}
