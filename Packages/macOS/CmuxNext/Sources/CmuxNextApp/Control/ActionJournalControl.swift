import CmuxNextActionJournal
import CmuxNextControl
import CmuxNextSettings
import Foundation

/// Control socket handler for `action_history.list` (`cmux history` and `action_history` MCP tool).
///
/// Runs completely off the main actor via `ControlMethod.async`: flushes the lock-free ring buffer
/// on the journal's background queue and returns filtered records merged from app + daemon files.
struct ActionJournalControl: Sendable {
    static let listMethod = "action_history.list"

    let journal: ActionJournal

    var methods: [ControlMethod] {
        let control = self
        return [
            ControlMethod.async(Self.listMethod) { call in
                try await control.list(call.params)
            }.withDeadline(.fixed(.seconds(10))),
        ]
    }

    func list(_ params: [String: JSONValue]) async throws -> JSONValue {
        let query = try Self.parseQuery(params, now: Date())
        let report = await journal.flushAndQuery(query)
        let data = try JSONEncoder().encode(report)
        return try JSONValue.parse(data)
    }

    static func parseQuery(_ params: [String: JSONValue], now: Date) throws -> ActionJournalQuery {
        var sinceMs: UInt64?
        if let ms = params["since_ms"]?.doubleValue, ms >= 0 {
            sinceMs = UInt64(ms)
        } else if let text = params["since"]?.stringValue {
            guard let seconds = parseActionJournalSinceSeconds(text) else {
                throw ControlError.invalidParams("since must look like 90s, 15m, 1h or 2d.")
            }
            let cutoff = max(0, now.addingTimeInterval(-seconds).timeIntervalSince1970 * 1000.0)
            sinceMs = UInt64(cutoff)
        }
        let limit = params["limit"]?.intValue ?? 200
        return ActionJournalQuery(
            sinceMs: sinceMs,
            kind: params["kind"]?.stringValue,
            actor: params["actor"]?.stringValue,
            targetKind: params["target_kind"]?.stringValue,
            workspaceID: params["workspace"]?.stringValue,
            workspaceKey: params["workspace_key"]?.stringValue,
            tabID: params["tab"]?.stringValue,
            limit: limit
        )
    }
}
