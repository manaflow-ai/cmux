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

    /// Computes both `title(summary, includingPrompt: true)` and `title(summary, includingPrompt: false)`
    /// in one pass, reusing already-decoded `identity` and `sessionName` and running `promptGist` on
    /// `summary["title"]` at most once.
    public static func titlePair(_ summary: [String: Any], identity: AgentSessionIdentity?, sessionName: String?)
        -> (title: String?, generatedTitle: String?) {
        let rawTitle = (summary["title"] as? String).flatMap {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
        }
        let titleSource = summary["titleSource"] as? String
        let hasGeneratedSource: Bool
        if let titleSource {
            hasGeneratedSource = titleSource == "harness" || titleSource == "generated"
                || titleSource == "adopted" || titleSource == keptTitleSource
                || (titleSource == "named" && !((summary["formerNames"] as? [Any])?.isEmpty ?? true))
        } else {
            hasGeneratedSource = false
        }
        var cachedGist: String??
        func rawTitleGist() -> String? {
            if let cachedGist { return cachedGist }
            let computed = rawTitle.flatMap(promptGist)
            cachedGist = .some(computed)
            return computed
        }
        func chatTitleWithPrompt() -> String? {
            if rawTitle != nil { return rawTitleGist() }
            return (summary["lastPrompt"] as? String).flatMap(promptGist)
        }
        let generated = hasGeneratedSource ? rawTitleGist() : nil
        let shown: String?
        if let given = identity?.displayName {
            shown = given
        } else if titleSource == keptTitleSource,
                  let trimmed = rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            shown = trimmed
        } else if let sessionName {
            shown = isOpaqueName(sessionName) ? chatTitleWithPrompt() ?? sessionName : sessionName
        } else {
            shown = chatTitleWithPrompt()
        }
        return (shown, generated)
    }
}
