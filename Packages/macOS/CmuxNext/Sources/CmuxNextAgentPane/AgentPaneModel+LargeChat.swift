extension AgentPaneModel {
    /// Whether session `id` is a large chat (the App's `LargeChatRenderers`, re-read whenever what it reads changes):
    /// its page then runs in a renderer apart from the one small chats share. Nil: no chat is.
    public static var isLargeChat: (@MainActor @Sendable (String) -> Bool)?

    /// Whether this pane's chat is a large one now (``isLargeChat``).
    var showsLargeChat: Bool {
        guard let sessionId, let isLargeChat = Self.isLargeChat else { return false }
        return isLargeChat(sessionId)
    }
}
