import Foundation

/// Folds one machine's session journal agent records into agent sessions
/// (plans/cmux-next/history.md 2, `agent`). Constant work per record;
/// records arrive in journal order, and a record at or below `cursor` is
/// ignored, so re-reading from an older cursor never double counts.
public nonisolated struct AgentSessionFold: Hashable, Sendable, Codable {
    public let machine: String
    /// The last applied journal sequence.
    public private(set) var cursor: UInt64 = 0
    /// Keyed `<provider>/<session id>`.
    public private(set) var sessions: [String: AgentSession] = [:]
    /// Most sessions kept; the least recently active go first.
    public let capacity: Int

    public init(machine: String, capacity: Int = 500) {
        self.machine = machine
        self.capacity = max(1, capacity)
    }

    /// Kinds the app asks the journal for.
    public static let journalKinds = ["agent.session.*", "agent.turn.*", "agent.state.changed"]

    public mutating func apply(_ records: [AgentJournalRecord]) {
        for record in records where record.sequence > cursor {
            apply(record)
            cursor = record.sequence
        }
        trim()
    }

    /// Newest activity first.
    public var ordered: [AgentSession] {
        sessions.values.sorted { ($0.lastActivityAt, $0.sessionID) > ($1.lastActivityAt, $1.sessionID) }
    }

    /// The daemon's coalesced activity row: each stamp moves a known session's last activity
    /// forward. It never makes a session and never changes when one started or ended.
    private mutating func apply(activity stamps: [AgentJournalRecord.Payload.Normalized.ActivityStamp]) {
        for stamp in stamps {
            guard let provider = stamp.adapter, let sessionID = stamp.agentSessionID,
                  let text = stamp.observedAtMs, let ms = Int64(text) else { continue }
            let key = "\(provider)/\(sessionID)"
            guard let idx = sessions.index(forKey: key) else { continue }
            let stampDate = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
            if stampDate > sessions.values[idx].lastActivityAt {
                sessions.values[idx].lastActivityAt = stampDate
            }
        }
    }

    private mutating func apply(_ record: AgentJournalRecord) {
        guard record.kind.hasPrefix("agent.") else { return }
        if let stamps = record.payload?.normalized?.activity {
            apply(activity: stamps)
            return
        }
        guard let normalized = record.payload?.normalized,
              let sessionID = normalized.agentSessionID ?? normalized.rootAgentSessionID, !sessionID.isEmpty else { return }
        let provider = record.payload?.adapter?.id ?? "agent"
        let time = Self.time(of: record)
        let key = "\(provider)/\(sessionID)"

        var terminal: String?
        var tab: String?
        var workspace: String?
        for subject in record.subjects {
            switch subject.kind {
            case "terminal":
                if terminal == nil { terminal = subject.id }
            case "tab":
                if tab == nil { tab = subject.id }
            case "workspace":
                if workspace == nil { workspace = subject.id }
            default:
                break
            }
        }

        if let idx = sessions.index(forKey: key) {
            updateSession(&sessions.values[idx], kind: record.kind, time: time, cwd: normalized.cwd,
                          terminal: terminal, tab: tab, workspace: workspace)
        } else {
            var session = AgentSession(machine: machine, provider: provider, sessionID: sessionID,
                                       startedAt: time, lastActivityAt: time)
            updateSession(&session, kind: record.kind, time: time, cwd: normalized.cwd,
                          terminal: terminal, tab: tab, workspace: workspace)
            sessions[key] = session
        }
    }

    @inline(__always)
    private func updateSession(
        _ session: inout AgentSession,
        kind: String,
        time: Date,
        cwd: String?,
        terminal: String?,
        tab: String?,
        workspace: String?
    ) {
        switch kind {
        case "agent.session.started":
            // A resumed session reuses its id: it runs again.
            if session.endedAt != nil { session.endedAt = nil }
            if time < session.startedAt { session.startedAt = time }
        case "agent.session.ended":
            session.endedAt = time
        default:
            if let ended = session.endedAt, time > ended { session.endedAt = nil }
        }
        if time > session.lastActivityAt { session.lastActivityAt = time }
        if let cwd, !cwd.isEmpty { session.cwd = cwd }
        if let terminal { session.terminal = terminal }
        if let tab { session.tab = tab }
        if let workspace { session.workspace = workspace }
    }

    private mutating func trim() {
        let excess = sessions.count - capacity
        guard excess > 0 else { return }
        if excess == 1 {
            var oldestKey: String?
            var oldestTime: Date = .distantFuture
            var oldestID: String = ""
            for (key, session) in sessions {
                if oldestKey == nil
                    || session.lastActivityAt < oldestTime
                    || (session.lastActivityAt == oldestTime && session.sessionID < oldestID) {
                    oldestKey = key
                    oldestTime = session.lastActivityAt
                    oldestID = session.sessionID
                }
            }
            if let oldestKey { sessions.removeValue(forKey: oldestKey) }
            return
        }
        var keys: [(key: String, lastActivityAt: Date, sessionID: String)] = []
        keys.reserveCapacity(sessions.count)
        for (key, session) in sessions {
            keys.append((key, session.lastActivityAt, session.sessionID))
        }
        keys.sort { ($0.lastActivityAt, $0.sessionID) > ($1.lastActivityAt, $1.sessionID) }
        for item in keys.dropFirst(capacity) {
            sessions.removeValue(forKey: item.key)
        }
    }

    /// The hook's own observation time, else the journal's occurrence time.
    static func time(of record: AgentJournalRecord) -> Date {
        if let text = record.payload?.normalized?.observedAtMs, let ms = Int64(text) {
            return Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        }
        return Date(timeIntervalSince1970: TimeInterval(record.occurredAtMs ?? 0) / 1000)
    }
}
