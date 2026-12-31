/// The chats page (`agentPane.searchChats`) as an agent page asks for it.
public nonisolated struct AgentChatSearch {
    public nonisolated init() {}
    static let action = "agentPane.searchChats"
    /// The argument that has the chat picked take the tab it was asked from (`/resume`).
    public static let resumesHere = "resumesHere"

    /// The arguments action `id` runs with. `/resume` names the chat it was typed in (`session`), so the
    /// chat picked opens in that chat's tab. Every other search (Show all, the + menu) names none and
    /// opens its pick through the app's Open Chat path.
    static func arguments(of id: String, session: String?) -> [String: String] {
        id == action && session != nil ? [resumesHere: "true"] : [:]
    }
}
