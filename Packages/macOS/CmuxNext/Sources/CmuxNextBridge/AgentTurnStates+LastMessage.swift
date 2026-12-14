import Foundation

nonisolated extension AgentTurnStates {
    /// A summary's reply preview. A user message is the raw prompt, not sidebar status.
    public static func lastMessage(_ summary: [String: Any]) -> String? {
        guard let message = summary["lastMessage"] as? [String: Any], message["role"] as? String != "user",
              let text = message["text"] as? String, !text.isEmpty else { return nil }
        return text
    }

    /// The last message of every session of a watch result.
    public static func lastMessages(_ result: [String: Any]) -> [String: String] {
        var messages: [String: String] = [:]
        for summary in (result["sessions"] as? [Any] ?? []).compactMap({ $0 as? [String: Any] }) {
            if let id = summary["sessionId"] as? String, let text = lastMessage(summary) { messages[id] = text }
        }
        return messages
    }
}
