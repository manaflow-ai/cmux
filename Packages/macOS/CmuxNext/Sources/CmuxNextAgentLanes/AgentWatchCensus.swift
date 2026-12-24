public import CmuxNextAgentPane
import Foundation

/// One local non-closed session's census facts decoded off the main actor from a `_acpmux/watch`
/// page or `_acpmux/session_changed` push, so Update When Idle reads drafts and Home Chief turns
/// from the existing push watch instead of polling `_acpmux/sessions` every second.
public nonisolated struct AgentWatchSessionFacts: Sendable, Equatable {
    /// Whether the session has a running agent process (`ready`, `running`, `waiting`).
    public var live: Bool
    /// Whether the session is in a turn (`running` or `waiting`).
    public var working: Bool
    /// Whether this session belongs to Home Chief.
    public var isChief: Bool
    /// Whether the session's composer holds unsent text (`hasDraft`).
    public var hasDraft: Bool
    /// Whether background work runs below an idle session (`workingBelow` while not in a turn).
    public var workingBelow: Bool
    /// Turn start timestamp for oldest-turn-first ordering (`.infinity` when not working).
    public var startedAt: Double
    /// Title, name, or session id for in-turn display (empty when not working).
    public var displayName: String

    /// Decodes one session summary. Returns `nil` for peer rows, closed sessions, and quiet idle
    /// sessions that contribute nothing to any census count.
    public static func of(summary: [String: Any]) -> Self? {
        guard (summary["peer"] as? String)?.isEmpty != false else { return nil }
        let status = summary["status"] as? String ?? ""
        guard status != "closed" else { return nil }
        let working = status == "running" || status == "waiting"
        let live = working || status == "ready"
        let hasDraft = summary["hasDraft"] as? Bool == true
        let workingBelow = summary["workingBelow"] as? Bool == true && !working
        guard live || working || hasDraft || workingBelow else { return nil }
        let startedAt = working
            ? (((summary["turn"] as? [String: Any])?["startedAt"] as? NSNumber)?.doubleValue ?? .infinity)
            : .infinity
        return Self(
            live: live,
            working: working,
            isChief: isChief(summary),
            hasDraft: hasDraft,
            workingBelow: workingBelow,
            startedAt: startedAt,
            displayName: working ? displayName(summary) : ""
        )
    }

    /// acpmux `capabilities.rs` `SESSION_IDLE_FACTS`.
    public static let idleFactsCapability = AcpmuxSessionCensus.idleFactsCapability

    /// Whether an `initialize` result advertises `session-idle-facts-v1`.
    public static func hasIdleFactsCapability(_ result: [String: Any]) -> Bool {
        let capabilities = ((result["_meta"] as? [String: Any])?["acpmux"] as? [String: Any])?["capabilities"] as? [Any]
        return capabilities?.contains { $0 as? String == AcpmuxSessionCensus.idleFactsCapability } == true
    }

    /// Summarizes tracked local non-closed session rows in the same shape as ``AcpmuxSessionCensus/parse(_:)``.
    public static func summarize(_ rows: some Sequence<Self>, idleFactsKnown: Bool) -> AcpmuxSessionCensus {
        var census = AcpmuxSessionCensus()
        census.idleFactsKnown = idleFactsKnown
        var busy: [(startedAt: Double, name: String)] = []
        for row in rows {
            if row.hasDraft { census.drafts += 1 }
            if row.workingBelow { census.workingBelow += 1 }
            if row.isChief {
                if row.working { census.chiefInTurn = true }
                continue
            }
            if row.live { census.live += 1 }
            guard row.working else { continue }
            census.inTurn += 1
            busy.append((row.startedAt, row.displayName))
        }
        census.inTurnNames = busy.sorted { $0.startedAt < $1.startedAt }.map(\.name)
        return census
    }

    private static func isChief(_ summary: [String: Any]) -> Bool {
        if let tags = summary["tags"] as? [String: Any], tags[AcpmuxSessionCensus.chiefTagKey] != nil { return true }
        if let name = summary["name"] as? String, name.hasPrefix(AcpmuxSessionCensus.chiefNamePrefix) { return true }
        if let harness = summary["harness"] as? String, harness.hasPrefix(AcpmuxSessionCensus.chiefCompactorPresetPrefix) { return true }
        return false
    }

    private static func displayName(_ summary: [String: Any]) -> String {
        for key in ["title", "name", "sessionId"] {
            if let value = summary[key] as? String, !value.isEmpty { return value }
        }
        return ""
    }
}
