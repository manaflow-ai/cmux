import CmuxMobileAgentChat
import Foundation

/// Whether the Mac still has a chat (2026-12-13).
///
/// A row of a chat can outlive the chat for a moment: the rows a Chats page opened again starts
/// from, a removal still on its way on a link that stalled. Tapping one asked the Mac's daemon
/// for a tab of a chat acpmux no longer had; the tab's history read was refused ("Session
/// exposure could not be resolved", the Mac's phone host cannot resolve a session that is gone)
/// and tried again for ever under "Loading chat…". So Open asks first (`LiveAgentChats.swift`),
/// and a tab whose history read fails asks too and stops when the chat is gone
/// (``AcpmuxSessionSource``).
///
/// The question is the chat's own `_acpmux/info {sessionId, waitLogs: false}`, the one read a
/// phone's link carries for any chat. The Mac is always asked: the row the phone holds is the
/// thing in doubt. The answers, as `cmux-tui/crates/acpmux/tests/fixtures/phone-chat-presence.json`
/// writes them and acpmux's, the Mac's phone host's and the phone's tests each hold their end to:
/// - a result: here;
/// - refused with `data.reason` `session.unknown`: gone. The Mac's phone host says so when
///   acpmux itself answered that no session matches (cmux-mobile-host `services.rs`
///   `unresolved_reply`). acpmux's own not-found (a hub not behind a phone host) reads the same;
/// - anything else is unknown: no answer in time, the same refusal with no reason (an older
///   Mac, or an agent service too slow to name the chat), a reply the phone cannot read.
///
/// Unknown never stops an open and never closes a tab by itself; only a tab's run of refused
/// history reads does (``AcpmuxSessionSource/goneAfterRefusals``).
///
/// Two earlier versions asked what a phone cannot be answered: `_acpmux/sessions {ids}` (a
/// capability no Mac lists) and `_acpmux/info {sessionIds, row}` (acpmux answers it on the
/// Mac's own socket only). Each passed against a stand-in that answered it; on a real pair the
/// first left the dead tab and the second opened no chat at all.
extension AcpmuxHub {
    /// Whether the Mac still has a chat, as far as this connection can say.
    public enum ChatPresence: Equatable, Sendable {
        /// The Mac has it.
        case here
        /// The Mac said it has no such chat.
        case gone
        /// The Mac did not answer in time, or cannot say.
        case unknown
    }

    /// `error.data.reason` of the Mac's phone host for a chat acpmux says it does not have.
    static let unknownSessionReason = "session.unknown"

    /// Whether `error` is the Mac's own word that it has no such chat.
    static func saysGone(_ error: any Error) -> Bool {
        guard let error = error as? AcpmuxConnection.RPCError else { return false }
        if error.reason == unknownSessionReason { return true }
        // acpmux itself (`session_name::not_found`), when no phone host stands between.
        return error.code == -32002 && error.message.hasPrefix("no session matches")
    }

    /// Whether the Mac still has chat `id`: one read of the chat's own info.
    public func presence(of id: String, timeout: Duration = .seconds(8)) async -> ChatPresence {
        guard isReady, let connection else { return .unknown }
        do {
            _ = try await connection.request("_acpmux/info", .object(["sessionId": .string(id), "waitLogs": .bool(false)]), timeout: timeout)
            return .here
        } catch {
            return Self.saysGone(error) && self.connection === connection ? .gone : .unknown
        }
    }
}
