public import CmuxNextActions
import CmuxNextAgentPane

extension AgentChatsPalettePage {
    /// The tab whose place the chat picked takes: the one `/resume` was typed in, or one with no chat yet
    /// (a New Tab page, a chat with nothing sent). nil for any other search (Command-K, Show all), which
    /// keeps the chat it was asked from.
    ///
    /// - Parameters:
    ///   - key: The tab's current key for the one the page named, which may have been provisional.
    ///   - isEmpty: Whether that tab holds no chat yet.
    public static func replacedTab(_ invocation: ActionInvocation, key: (String) -> String, isEmpty: (String) -> Bool) -> String? {
        guard let target = invocation.target, target.kind == .tab else { return nil }
        let tab = key(target.id)
        return invocation[AgentPaneModel.resumesHereArgument]?.stringValue == "true" || isEmpty(tab) ? tab : nil
    }
}
