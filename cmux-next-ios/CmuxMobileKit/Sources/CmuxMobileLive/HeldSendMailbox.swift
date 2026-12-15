import CmuxMobileNotifications
import Foundation

@MainActor
protocol HeldSendMailbox: AnyObject {
    /// Whether `macID` takes `send` items now: it advertised chat sends, and its box key checks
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

    static func supported(by capabilities: Set<String>) -> Bool {
        capabilities.contains("mailbox-chat-send-v1") || capabilities.contains("mailbox-send-v1")
    }

    func canPost(at now: Date) -> Bool {
        UUID(uuidString: promptID)?.uuidString.lowercased() == promptID &&
            text.utf8.count <= MailboxReply.maxTextBytes &&
            now.timeIntervalSince(tappedAt) <= MailboxReply.sendLifetime - 5
    }
}
