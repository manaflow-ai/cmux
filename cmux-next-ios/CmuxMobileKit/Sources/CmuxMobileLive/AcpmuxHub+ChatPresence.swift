import CmuxMobileAgentChat
import Foundation

/// Whether the Mac still has a chat (2026-12-13).
///
/// A row of a chat can outlive the chat for a moment: the rows a Chats page opened again starts
/// from, a removal still on its way. Tapping one asked the Mac's daemon for a tab of a chat
/// acpmux no longer had; the tab's history read was refused ("Session exposure could not be
/// resolved", the Mac's phone host cannot resolve a session that is gone) and tried again for
/// ever under "Loading chat…". So Open asks first (`LiveAgentChats.swift`), and a tab whose
/// history read fails asks too and stops when the chat is gone (``AcpmuxSessionSource``).
///
/// Gone is only ever the Mac's own word for that id (`_acpmux/sessions {ids}` names it in
/// `missing`). A chat the hub merely does not hold, a Mac that does not answer, or one from
/// before reads by id, is unknown: nothing is closed or refused as deleted on a guess.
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

    /// Whether the Mac still has chat `id`: at once when the hub holds its row on a connection
    /// that dropped no notice (a removal would have taken the row), else one read by id.
    public func presence(of id: String, timeout: Duration = .seconds(8)) async -> ChatPresence {
        guard isReady, let connection else { return .unknown }
        if !readingRest, !droppedSinceWatch, sessions[id] != nil { return .here }
        if capabilities.contains(AcpmuxSessionCap.idsCapability) {
            guard let reply = try? await connection.request("_acpmux/sessions", .object(["ids": .array([.string(id)])]), timeout: timeout),
                  self.connection === connection else { return .unknown }
            if (reply["sessions"]?.arrayValue ?? []).contains(where: { $0["sessionId"]?.stringValue == id }) { return .here }
            if (reply["missing"]?.arrayValue ?? []).contains(.string(id)) { return .gone }
            return .unknown
        }
        // A Mac from before reads by id: its `_acpmux/info` answers for a chat it has; a refusal
        // says nothing (a slow agent service is refused the same way).
        let info = try? await connection.request("_acpmux/info", .object(["sessionId": .string(id), "waitLogs": .bool(false)]), timeout: timeout)
        return info != nil ? .here : .unknown
    }
}
