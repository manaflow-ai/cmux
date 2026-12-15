import Foundation

@MainActor
protocol HeldSendMailbox: AnyObject {
    /// Whether `macID` takes `send` items now: it listed `mailbox-send-v1`, and its box key checks
    /// against its pinned identity key.
    func holdsSends(accountID: String, macID: String) -> Bool
    /// Posts the send and follows it until the mailbox settles it: true, the Mac applied it;
    /// false, it ended unapplied (expired, refused, not confirmed) or could not be posted.
    func holdSend(_ send: HeldSend) async -> Bool
}

/// One chat send for the mailbox.
struct HeldSend: Equatable, Sendable {
    var macID: String
    var sessionID: String
    var promptID: String
    var text: String
    var steer: Bool
    /// When the person tapped Send: the item's issue time.
    var tappedAt: Date
}
