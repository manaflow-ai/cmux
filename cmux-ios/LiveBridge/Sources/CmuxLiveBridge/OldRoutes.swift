import CmuxMobileChief

/// Makes the old layer's conversation routes (`MacConversationRoute`, `CloudConversationRoute`),
/// which name a conversation to `MacHomeFeed.session(for:)` and `ChiefSources.cloudConversation(_:)`.
enum OldRoutes {
    /// A conversation of the focused Mac's list other than the Mac's own Chief.
    static func mac(conversationID: String, chief: String?, title: String) -> MacConversationRoute? {
        MacConversationRoute(conversationID: conversationID, chief: chief, title: title)
    }

    /// A Cloud Chief's main conversation, for a Chief this phone does not have open.
    static func cloud(conversationID: String, title: String, chief: String?) -> CloudConversationRoute? {
        CloudConversationRoute(conversationID: conversationID, title: title, chief: chief)
    }
}
