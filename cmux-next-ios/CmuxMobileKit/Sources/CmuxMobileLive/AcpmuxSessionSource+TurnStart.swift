import CmuxMobileAgentChat
import Foundation

/// The prompt that starts a turn longer than one older page.
///
/// An older read used to page back through such a turn, 256 KB at a time, until a page held its
/// prompt, and showed nothing until then. One Codex chat of Aziz's (2026-12-18, the chat in his
/// recording) is two turns, the first of them 107,000 records: its first older page took 353
/// reads and 83 MB before anything showed, about a minute over the relay, and one failed read
/// among them threw the rest away, so the chat sat on its spinner. Now the first read that holds
/// no prompt is followed by one small read of the prompt alone (`kinds: ["user_message"]`), and
/// the turn shows under it with its newest records: the open already shows a long newest turn
/// that way (``readPages``). The records between are not read, on the phone as at the open.
extension AcpmuxSessionSource {
    /// User messages one turn-start read asks for: a long turn's steered messages are user
    /// messages too, and are read past to its prompt.
    static let turnStartLimit = 16

    /// The prompt that starts the turn holding the records before `before`: the newest prompt
    /// before it, read `turnStartLimit` user messages at a time. Nil when the log holds none
    /// there (a chat that starts inside a turn). The prompt always has its seq.
    static func turnStart(before: Int, read: @MainActor (_ before: Int) async throws -> JSONValue) async throws -> JSONValue? {
        var cursor = before
        while true {
            let reply = try await read(cursor)
            let records = reply["events"]?.arrayValue ?? []
            if let prompt = lastPrompt(records) { return prompt }
            guard reply["hasMore"] == .bool(true), let oldest = records.first.flatMap(firstSeq),
                  oldest.isFinite, oldest >= 0, Int(oldest) < cursor else { return nil }
            cursor = Int(oldest)
        }
    }

    /// One read of the user messages before `before`, newest last: what ``turnStart(before:read:)`` reads.
    static func userMessages(_ hub: AcpmuxHub, sessionID: String, before: Int) async throws -> JSONValue {
        try await hub.request("_acpmux/events", .object([
            "sessionId": .string(sessionID), "beforeSeq": .number(Double(before)),
            "limit": .number(Double(turnStartLimit)), "kinds": .array([.string("user_message")]),
        ]), timeout: pageTimeout)
    }

    /// With the link down: the prompt before `before` in the kept copy, nil when it holds none there.
    static func keptTurnStart(_ kept: [JSONValue], before: Int) -> JSONValue? {
        kept.last { isPrompt($0) && ($0["seq"]?.numberValue ?? .infinity) < Double(before) }
    }

    /// The newest prompt with a seq in `records`, nil when they hold none.
    static func lastPrompt(_ records: [JSONValue]) -> JSONValue? {
        records.last { isPrompt($0) && $0["seq"]?.numberValue != nil }
    }
}
