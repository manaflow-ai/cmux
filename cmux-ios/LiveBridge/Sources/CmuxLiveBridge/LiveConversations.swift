import CmuxDomain

/// `ChiefConversations` over the old Chief sessions: one `LiveConversation` per Chief, kept for
/// the account's whole sign-in, so a draft and a running turn survive leaving the screen.
@MainActor
final class LiveConversations: ChiefConversations {
    private var open: [Chief.ID: LiveConversation] = [:]

    func conversation(for chief: Chief) -> any ChiefConversation {
        if let conversation = open[chief.id] {
            conversation.update(chief)
            return conversation
        }
        let conversation = LiveConversation(chief: chief)
        open[chief.id] = conversation
        return conversation
    }

    /// The account signed out: every conversation stops following its session and ends its streams.
    func stop() {
        for conversation in open.values { conversation.shutDown() }
        open = [:]
    }
}
