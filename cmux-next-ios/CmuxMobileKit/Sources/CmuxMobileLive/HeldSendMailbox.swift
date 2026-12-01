#if canImport(CmuxMobileLinkFFI)
import Foundation

/// The Mac's server mailbox, for a chat's held sends ("Keep Sends While Offline"): a send the
/// link has not taken within a short bound, or any while the link is down, waits there as a
/// `send` item (PROTOCOL.md "Store and forward") with its own `promptId` as the item id, and the
/// Mac applies it once when it is back (its spent file, and acpmux runs a `promptId` once). Leo,
/// 2026-12-01: "you can just type and you can just send, and that can eventually just be like
/// caught and, you know, queued up by our servers". What goes when is the Rust outbox's
/// (`ChatPromptOutbox.mailbox_due`); this is only the post, the signing and the polling.
@MainActor
protocol HeldSendMailbox: AnyObject {
    /// Whether `macID` takes `send` items now: it listed `mailbox-send-v1`, and its box key checks
    /// against its pinned identity key.
    func holdsSends(macID: String) -> Bool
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
#endif
