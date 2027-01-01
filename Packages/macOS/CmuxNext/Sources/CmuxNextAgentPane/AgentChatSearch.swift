/// One run of the chats page (`agentPane.searchChats`), as an agent page asks for it.
public nonisolated struct AgentChatSearch {
    static let action = "agentPane.searchChats"
    /// The argument that has the chat picked take the tab it was asked from (`/resume`).
    public static let resumesHere = "resumesHere"

    /// The action the page runs, and the chat it names.
    let id: String
    let session: String?

    /// The arguments the action runs with. `/resume` names the chat it was typed in, so the chat picked
    /// opens in that chat's tab. Every other search (Show all, the + menu) names none and opens its pick
    /// through the app's Open Chat path.
    var arguments: [String: String] { id == Self.action && session != nil ? [Self.resumesHere: "true"] : [:] }
}
