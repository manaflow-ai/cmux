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
/// The prompt that starts a turn, and whether the chat has anything older than it.
struct TurnStart: Sendable {
    var prompt: JSONValue
    /// The prompt's seq.
    var seq: Int
    /// Older records exist before the prompt (older turns). False only when the Mac said the
    /// prompt is the chat's first user message: then the chat starts there, as at the open.
    var earlier: Bool
}

extension AcpmuxSessionSource {
    /// User messages one turn-start read asks for: a long turn's steered messages are user
    /// messages too, and are read past to its prompt.
    static let turnStartLimit = 16
    /// Turn-start reads before the search gives up (``turnStartLimit`` each: 128 steered
    /// messages). Then the turn is read back page by page, as before.
    static let turnStartReads = 8

    /// The prompt that starts the turn holding the records before `before`: the newest prompt
    /// before it, read ``turnStartLimit`` user messages at a time, at most ``turnStartReads``
    /// times. Nil when the log holds none there (a chat that starts inside a turn), when the
    /// search runs out, or when the Mac answered other kinds than user messages (one that ignores
    /// `kinds` would have the search page back through the whole turn, a few records a read).
    static func turnStart(before: Int, read: @MainActor (_ before: Int) async throws -> JSONValue) async throws -> TurnStart? {
        var cursor = before
        for _ in 0 ..< turnStartReads {
            let reply = try await read(cursor)
            let records = reply["events"]?.arrayValue ?? []
            guard records.allSatisfy({ $0["kind"]?.stringValue == "user_message" }) else { return nil }
            let hasMore = reply["hasMore"] == .bool(true)
            if let index = records.lastIndex(where: { isPrompt($0) && Self.seq($0, below: cursor) != nil }),
               let at = Self.seq(records[index], below: cursor) {
                return TurnStart(prompt: records[index], seq: at, earlier: index > 0 || hasMore)
            }
            guard hasMore, let oldest = records.first.flatMap(firstSeq),
                  oldest.isFinite, oldest >= 0, Int(oldest) < cursor else { return nil }
            cursor = Int(oldest)
        }
        return nil
    }

    /// A record's seq when it is below `cursor` (a Mac that ignores `beforeSeq` sends newer ones).
    static func seq(_ record: JSONValue, below cursor: Int) -> Int? {
        guard let seq = record["seq"]?.numberValue, seq.isFinite, seq >= 0, seq < Double(cursor) else { return nil }
        return Int(seq)
    }

    /// One read of the user messages before `before`, newest last: what ``turnStart(before:read:)`` reads.
    static func userMessages(_ hub: AcpmuxHub, sessionID: String, before: Int) async throws -> JSONValue {
        try await hub.request("_acpmux/events", .object([
            "sessionId": .string(sessionID), "beforeSeq": .number(Double(before)),
            "limit": .number(Double(turnStartLimit)), "kinds": .array([.string("user_message")]),
        ]), timeout: pageTimeout)
    }

    /// The newest prompt before `before` in records this phone holds (the kept copy, a page on
    /// disk), nil when they hold none there. `more`: what holds them says older records exist.
    static func heldTurnStart(_ records: [JSONValue], before: Int, more: Bool) -> TurnStart? {
        guard let index = records.lastIndex(where: { isPrompt($0) && Self.seq($0, below: before) != nil }),
              let at = Self.seq(records[index], below: before) else { return nil }
        return TurnStart(prompt: records[index], seq: at, earlier: index > 0 || more)
    }
}
