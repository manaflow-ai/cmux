import Foundation

/// Holds sends that met a link on its way down, so a dropped link is never shown as a refusal
/// (the iPhone's Chief, cmux-next-ios T23: a send that met the link going down turned Not Delivered
/// after its reply deadline, though the link was back seconds later).
///
/// The store tells it about each send and asks it what a failed send becomes: `.waiting(text)`
/// (the row says so and the outbox sends it again later through ``ConversationStore/resend(clientID:)``,
/// under the same client id, which the service dedupes) or `.failed(reason)` (Not Delivered, Try
/// Again). The decisions are the owner's (the phone's Chief keeps them in Rust); without an outbox a
/// failed send is Not Delivered at once.
@MainActor
public protocol ConversationSendOutbox: AnyObject {
    /// `clientID` goes out now: a new message, its Try Again, or a resend the outbox asked for.
    func willSend(clientID: String)
    /// The send of `clientID` threw `error`: what its row shows now.
    func sendFailed(clientID: String, error: any Error) -> ConversationDelivery
    /// The other side has the message (its answer, an event or a page named it).
    func delivered(clientID: String)
    /// Deleted for me before it was delivered: never sent again.
    func dropped(clientID: String)
    /// Why `messages` new messages with `mediaBytes` of attachments between them cannot be taken
    /// now (the outbox keeps what it holds until it is delivered and has no room for more), or
    /// nil when they can. Asked before a message leaves its composer, so a refused one stays there.
    func refusal(messages: Int, mediaBytes: Int) -> ConversationSendRefusal?
}

extension ConversationSendOutbox {
    public func refusal(messages: Int, mediaBytes: Int) -> ConversationSendRefusal? { nil }
}

/// Why a new message is not taken (``ConversationSendOutbox/refusal(messages:mediaBytes:)``). Nothing
/// already waiting is let go to make room: the new one stays with its sender, who is told.
public enum ConversationSendRefusal: Sendable, Hashable {
    /// As many messages wait to be delivered as the outbox keeps.
    case tooManyWaiting
    /// The attachments of the messages waiting use the room kept for them.
    case mediaRoomUsed
    /// This message's own attachments are more than the outbox ever keeps.
    case attachmentsTooLarge
}
