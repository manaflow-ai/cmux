import CmuxMobileAgentChat
import Foundation

/// The Mac's refusal of a pick the person made for a chat (its model, effort, mode or an option)
/// shows in that chat in the Mac's own words, never dropped (T45, Aziz: "Everything should be
/// allowed by default"; the Mac decides, and its refusal shows as it comes). A new chat gets the
/// picks made before its first message while it starts, before it is open on the phone: the
/// refusal waits for the chat's first reader.
extension AcpmuxHub {
    /// How many chats' refusals wait at most for their chat to open (the newest are kept).
    static let refusedPicksLimit = 32

    /// Shows `messages`, the Mac's refusals of picks for `session`, in that chat: at once when
    /// it is open here, else once, to the chat's first reader (``takeRefusedPicks(_:)``).
    func noteRefusedPicks(_ messages: [String], session: String) {
        var said: [String] = []
        for message in messages where !message.isEmpty && !said.contains(message) { said.append(message) }
        guard !said.isEmpty else { return }
        if isOpen(session) {
            emitLocal(.clientError(said.joined(separator: "\n")), sessionID: session)
            return
        }
        let kept = refusedPicks.first { $0.session == session }?.messages ?? []
        refusedPicks.removeAll { $0.session == session }
        refusedPicks.append((session, kept + said.filter { !kept.contains($0) }))
        if refusedPicks.count > Self.refusedPicksLimit { refusedPicks.removeFirst(refusedPicks.count - Self.refusedPicksLimit) }
    }

    /// The refusals waiting for `session` to open, as one message, and forgets them; nil: none.
    func takeRefusedPicks(_ session: String) -> String? {
        guard let index = refusedPicks.firstIndex(where: { $0.session == session }) else { return nil }
        return refusedPicks.remove(at: index).messages.joined(separator: "\n")
    }
}
