#if canImport(UIKit)
import CmuxConversationCore

extension ConversationSendRefusal {
    /// Why Chief did not take a message, in the words its composer's alert uses: for a message sent from
    /// outside the composer (the Share extension's, ShareDeliveries).
    public var chiefText: String { ChiefConversationContainer.refusalText(self) }
}
#endif
