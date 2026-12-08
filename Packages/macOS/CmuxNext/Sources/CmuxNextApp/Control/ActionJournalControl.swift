import CmuxNextActionJournal
import CmuxNextControl
import CmuxNextSettings
import Foundation

/// Control socket handlers for `action_history.list` and O(1) `action_history.check_closed`.
///
/// Runs completely off the main actor via `ControlMethod.async`:
/// - `action_history.check_closed`: reads the in-memory `UserClosedState` directly (< 1 µs, 0 disk I/O).
/// - `action_history.list`: flushes the lock-free ring off-main and scans newest-first with early stop.
struct ActionJournalControl: Sendable {
    static let listMethod = "action_history.list"
    static let checkClosedMethod = "action_history.check_closed"

    let journal: ActionJournal

    var methods: [ControlMethod] {
        let control = self
        return [
            ControlMethod.async(Self.listMethod) { call in
                try await control.list(call.params)
            }.withDeadline(.fixed(.seconds(10))),
            ControlMethod.async(Self.checkClosedMethod) { call in
                control.checkClosed(call.params)
            }.withDeadline(.fixed(.seconds(2))),
        ]
    }

    nonisolated func checkClosed(_ params: [String: JSONValue]) -> JSONValue {
        let workspaceID = params["workspace"]?.stringValue
        let workspaceKey = params["workspace_key"]?.stringValue
        let tabID = params["tab"]?.stringValue
        var closed = false
        if workspaceID != nil || workspaceKey != nil {
            closed = journal.wasWorkspaceClosedByUser(workspaceID: workspaceID, workspaceKey: workspaceKey)
        }
        if !closed, let tabID {
            closed = journal.wasTabClosedByUser(tabID: tabID)
        }
        return .object(["closed_by_user": .bool(closed)])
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
        let rawActor = params["actor"]?.stringValue
        let actor = rawActor?.lowercased() == "all" ? nil : rawActor
        return ActionJournalQuery(
            sinceMs: sinceMs,
            kind: params["kind"]?.stringValue,
            actor: actor,
            targetKind: params["target_kind"]?.stringValue,
            workspaceID: params["workspace"]?.stringValue,
            workspaceKey: params["workspace_key"]?.stringValue,
            tabID: params["tab"]?.stringValue,
            limit: limit
        )
    }
}
