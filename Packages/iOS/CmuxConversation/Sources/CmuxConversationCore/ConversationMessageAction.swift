import Foundation

/// A button under one message of the transcript, set by the app that owns the conversation: "Try
/// Again" under a reply that failed, so the transcript row that says what went wrong also offers
/// the way out, with no toast repeating it. One at a time; the app clears it when it no longer
/// applies.
public struct ConversationMessageAction: Hashable, Sendable {
    /// The message the button sits under.
    public var messageID: String
    /// The button's title, localized by the app.
    public var title: String

    public init(messageID: String, title: String) {
        self.messageID = messageID
        self.title = title
    }
}

extension ConversationStore {
    /// Shows `action` under its message (nil: none), and what a tap on it runs. The row of the
    /// message it leaves and the row it lands on are drawn again.
    public func setMessageAction(_ action: ConversationMessageAction?, perform: (@MainActor () -> Void)?) {
        messageActionHandler = action == nil ? nil : perform
        guard action != messageAction else { return }
        let touched = [messageAction?.messageID, action?.messageID].compactMap { $0.flatMap { indexByID[$0] } }.min()
        messageAction = action
        // Only those rows change: the messages before the lower one keep theirs.
        recordTranscriptChange(from: touched ?? messages.count)
        notifyAfterObservers(.live(insertedRowIDs: [], sentByMe: false))
    }

    /// A tap on the button under `messageID`: runs its action while it is still the one shown.
    public func performMessageAction(messageID: String) {
        guard messageAction?.messageID == messageID else { return }
        messageActionHandler?()
    }
}
