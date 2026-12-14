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
/// The Mac is always asked: the row the phone holds is the thing in doubt. Gone is the Mac's
/// own word twice over: its list has no row for the id (`_acpmux/info {sessionIds, row}` names
/// it in `missing`, capability `info-rows-v1`), and the chat's own `_acpmux/info` is refused
/// (that one also finds a chat on another machine, which the rows by key do not without its
/// peer's name). A Mac that does not answer, or one from before rows by key, is unknown: no
/// single read calls a chat deleted on a guess (a tab's run of refusals ends it there:
/// ``AcpmuxSessionSource/goneAfterRefusals``).
///
/// `cmux-tui/crates/acpmux/tests/fixtures/phone-chat-presence.json` holds both requests and the
/// answers; acpmux's test runs them on the real daemon and the phone's tests hold the hub and
/// their stand-in Mac to the same file. The first version asked `_acpmux/sessions {ids}` under
/// a capability only its own test's stand-in listed.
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

    /// `_acpmux/info {sessionIds, row: true}`: the list's rows by key, and the keys with none.
    static let rowsCapability = "info-rows-v1"

    /// Whether the Mac still has chat `id`: one read of its row by key, and when the Mac names
    /// it missing, one of the chat's own info.
    public func presence(of id: String, timeout: Duration = .seconds(8)) async -> ChatPresence {
        guard isReady, let connection else { return .unknown }
        let own: JSONValue = .object(["sessionId": .string(id), "waitLogs": .bool(false)])
        guard capabilities.contains(Self.rowsCapability) else {
            // A Mac from before rows by key: its `_acpmux/info` answers for a chat it has; a
            // refusal says nothing (a slow agent service is refused the same way).
            let info = try? await connection.request("_acpmux/info", own, timeout: timeout)
            return info != nil ? .here : .unknown
        }
        // A chat on another machine is listed under its peer's name.
        let peer = sessions[id]?.peer
        let key = peer.map { "\($0)/\(id)" } ?? id
        guard let reply = try? await connection.request("_acpmux/info", .object(["sessionIds": .array([.string(key)]), "row": .bool(true)]), timeout: timeout),
              self.connection === connection else { return .unknown }
        if (reply["rows"]?.arrayValue ?? []).contains(where: { $0["sessionId"]?.stringValue == id }) { return .here }
        // Not named either way (a reply cut short, a row the Mac does not show this phone), or
        // another machine's row its Mac holds no copy of right now: no word on the chat.
        guard peer == nil, (reply["missing"]?.arrayValue ?? []).contains(.string(key)) else { return .unknown }
        do {
            _ = try await connection.request("_acpmux/info", own, timeout: timeout)
            return .here
        } catch is AcpmuxConnection.RPCError {
            return self.connection === connection ? .gone : .unknown
        } catch {
            return .unknown
        }
    }
}
