import CmuxMobileAgentChat
import CmuxMobileModel
import Foundation

/// cmux Wrapped's year from a Mac: acpmux `_acpmux/sessions {limit, cursor, localOnly}`, the read the
/// Chats list already sends, with every session kept (archived ones and the ones agents started too),
/// so the year counts all of the Mac's own work. `localOnly` leaves out peers' sessions: each Mac counts
/// its own, and a session never counts twice across the account's Macs.
extension LiveWorkspaceCreationBackend: WrappedSessionSource {
    public func canReadWrappedSessions(on macID: String) -> Bool { canListAgentChats(on: macID) }

    public func wrappedSessions(on macID: String, cursor: String?) async throws -> (sessions: [WrappedSession], next: String?) {
        let acpmux = try await readyAcpmux(macID)
        var params: [String: JSONValue] = ["limit": .number(Double(WrappedLoader.pageSize)), "localOnly": .bool(true)]
        if let cursor { params["cursor"] = .string(cursor) }
        let reply = try await acpmux.request("_acpmux/sessions", .object(params), timeout: .seconds(30))
        return Self.wrappedPage(reply, macID: macID)
    }

    /// A `_acpmux/sessions` reply as Wrapped's sessions and the next cursor.
    nonisolated static func wrappedPage(_ reply: JSONValue, macID: String) -> (sessions: [WrappedSession], next: String?) {
        ((reply["sessions"]?.arrayValue ?? []).compactMap { wrappedSession($0, macID: macID) }, reply["nextCursor"]?.stringValue)
    }

    /// One acpmux `SessionSummary` as a Wrapped session; nil for a peer's, a one-shot background session
    /// (`ephemeral`: a probe or `acpmux exec`, no chat a person had) and a row without a start time.
    nonisolated static func wrappedSession(_ value: JSONValue, macID: String) -> WrappedSession? {
        guard let id = value["sessionId"]?.stringValue, !id.isEmpty,
              let harness = value["harness"]?.stringValue, !harness.isEmpty,
              let created = value["createdAt"]?.numberValue, created > 0 else { return nil }
        if let peer = value["peer"]?.stringValue, !peer.isEmpty { return nil }
        if value["ephemeral"] == .bool(true) { return nil }
        let createdAt = Date(timeIntervalSince1970: created / 1000)
        let updatedAt = value["updatedAt"]?.numberValue.map { Date(timeIntervalSince1970: $0 / 1000) } ?? createdAt
        let byAgent = ["spawnedBy", "startedBy", "parent"].contains { value[$0]?.stringValue?.isEmpty == false }
            || value["createdBy"]?["kind"]?.stringValue == "agent"
        let prs = (value["pullRequests"]?.arrayValue ?? []).compactMap(\.stringValue)
        return WrappedSession(
            id: id, macID: macID, harness: harness, model: value["model"]?.stringValue,
            cwd: value["cwd"]?.stringValue ?? "", title: value["title"]?.stringValue ?? value["name"]?.stringValue,
            createdAt: createdAt, updatedAt: max(updatedAt, createdAt),
            turns: Int(value["turnCount"]?.numberValue ?? 0), pullRequests: prs, startedByAgent: byAgent)
    }
}

#if os(iOS)
extension MultiMacWorkspaceBackend: WrappedSessionSource {
    public func canReadWrappedSessions(on macID: String) -> Bool { linked(macID)?.canReadWrappedSessions(on: macID) ?? false }

    public func wrappedSessions(on macID: String, cursor: String?) async throws -> (sessions: [WrappedSession], next: String?) {
        guard let backend = linked(macID) else { throw WorkspaceCreationError("Not connected") }
        return try await backend.wrappedSessions(on: macID, cursor: cursor)
    }
}
#endif
