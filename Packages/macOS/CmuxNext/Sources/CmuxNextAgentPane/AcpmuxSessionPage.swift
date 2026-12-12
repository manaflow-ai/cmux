import Foundation

/// One page of an acpmux peer's closed chats, newest first: `_acpmux/sessions {peer, status:
/// "closed", limit, cursor}` on this Mac's daemon, which answers from the peer rows it mirrors (no
/// peer is asked). The sidebar's Older row reads a page at a time instead of the whole list.
public nonisolated struct AcpmuxSessionPage: Sendable {
    /// One closed chat.
    public struct Chat: Hashable, Sendable {
        public let id: String
        public let title: String
        public let harness: String?

        public init(id: String, title: String, harness: String?) {
            (self.id, self.title, self.harness) = (id, title, harness)
        }
    }

    /// The chats and the cursor of the next page (nil when this was the last).
    public struct Page: Hashable, Sendable {
        public let chats: [Chat]
        public let next: String?

        public init(chats: [Chat], next: String?) {
            (self.chats, self.next) = (chats, next)
        }
    }

    /// One matching message from `_acpmux/session_search {allSessions: true}`.
    public struct SearchHit: Hashable, Sendable {
        public let sessionID: String
        public let sessionName: String
        public let title: String?
        public let harness: String?
        public let agentSessionID: String?
        public let host: String?
        public let at: UInt64
        public let seq: UInt64
        public let isAnswer: Bool
        public let preview: String
        public let matches: Int

        public init(sessionID: String, sessionName: String, title: String? = nil, harness: String? = nil,
                    agentSessionID: String? = nil, host: String? = nil, at: UInt64 = 0, seq: UInt64 = 0,
                    isAnswer: Bool = true, preview: String, matches: Int = 1) {
            self.sessionID = sessionID
            self.sessionName = sessionName
            self.title = title
            self.harness = harness
            self.agentSessionID = agentSessionID
            self.host = host
            self.at = at
            self.seq = seq
            self.isAnswer = isAnswer
            self.preview = preview
            self.matches = matches
        }
    }

    let socketPath: String

    public init(socketPath: String) { self.socketPath = socketPath }

    /// Cross-session search across this Mac's acpmux store (open, closed and evicted chats) and
    /// connected peers (`_acpmux/session_search {allSessions: true}`).
    @concurrent public func searchAll(query: String, limit: Int = 50, perSession: Int = 1, timeoutMs: Int = 3_000,
                                      // timeout: a search answers while the user types; past 5 s the palette shows the other results instead of waiting.
                                      deadline: Duration = .seconds(5)) async throws -> [SearchHit] {
        let params: [String: any Sendable] = [
            "allSessions": true,
            "query": query,
            "limit": max(1, limit),
            "perSession": max(1, perSession),
            "timeoutMs": max(500, timeoutMs),
        ]
        let result = try await AcpmuxStatusClient.call(socketPath: socketPath, method: "_acpmux/session_search",
                                                       params: params, deadline: deadline)
        return Self.searchHits(in: result)
    }

    /// Parses `_acpmux/session_search {allSessions: true}` hits, keeping the newest hit per
    /// `(host, sessionId)` even against an older daemon that ignores `perSession`.
    public static func searchHits(in result: [String: Any]) -> [SearchHit] {
        let raw = result["hits"] as? [[String: Any]] ?? []
        var order: [String] = []
        var kept: [String: SearchHit] = [:]
        for entry in raw {
            guard let sessionID = entry["sessionId"] as? String, !sessionID.isEmpty,
                  let preview = entry["preview"] as? String, !preview.isEmpty else { continue }
            let host = (entry["host"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let key = "\(host ?? "")\u{1F}\(sessionID)"
            let reportedMatches = (entry["matches"] as? NSNumber)?.intValue
            if let existing = kept[key] {
                let updatedCount = reportedMatches.map { max(existing.matches, $0) } ?? (existing.matches + 1)
                kept[key] = SearchHit(
                    sessionID: existing.sessionID, sessionName: existing.sessionName, title: existing.title,
                    harness: existing.harness, agentSessionID: existing.agentSessionID, host: existing.host,
                    at: existing.at, seq: existing.seq, isAnswer: existing.isAnswer, preview: existing.preview,
                    matches: updatedCount
                )
                continue
            }
            let sessionName = (entry["session"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? sessionID
            let title = (entry["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let harness = (entry["harness"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let agentSessionID = (entry["agentSessionId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let at = (entry["at"] as? NSNumber)?.uint64Value ?? 0
            let seq = (entry["seq"] as? NSNumber)?.uint64Value ?? 0
            let isAnswer = (entry["role"] as? String) != "user"
            order.append(key)
            kept[key] = SearchHit(
                sessionID: sessionID, sessionName: sessionName, title: title, harness: harness,
                agentSessionID: agentSessionID, host: host, at: at, seq: seq, isAnswer: isAnswer,
                preview: preview, matches: max(1, reportedMatches ?? 1)
            )
        }
        return order.compactMap { kept[$0] }
    }

    @concurrent public func closed(peer: String, cursor: String?, limit: Int, deadline: Duration = AcpmuxEnvironment.answerDeadline) async throws -> Page {
        var params: [String: any Sendable] = ["peer": peer, "status": "closed", "limit": limit]
        if let cursor { params["cursor"] = cursor }
        let result = try await AcpmuxStatusClient.call(socketPath: socketPath, method: "_acpmux/sessions", params: params, deadline: deadline)
        return Self.page(result, peer: peer)
    }

    /// One session by id, open or closed, on this Mac or a peer it mirrors (`peer` names that
    /// peer, nil for this Mac's): the `cmux://session/<id>` question names it. Nil when acpmux has
    /// no such session. `_acpmux/resolve` reads one local or mirrored row in
    /// its exact-id mode.
    @concurrent public func session(_ id: String, deadline: Duration = AcpmuxEnvironment.answerDeadline) async throws -> (chat: Chat, peer: String?)? {
        guard let result = try await AcpmuxStatusClient.sessionSummary(socketPath: socketPath, sessionId: id, deadline: deadline) else { return nil }
        return Self.chat(id, in: result)
    }

    /// One session's whole summary by exact id (`_acpmux/resolve`), open or closed, on this Mac or a peer it
    /// mirrors; nil when acpmux has no such session. Home reads its `movedTo` and `moveEpoch` to follow a
    /// Chief's agent where it moved.
    @concurrent public func summary(_ id: String, deadline: Duration = AcpmuxEnvironment.answerDeadline) async throws -> sending [String: Any]? {
        try await AcpmuxStatusClient.sessionSummary(socketPath: socketPath, sessionId: id, deadline: deadline)
    }

    /// The acpmux session an agent link names (`cmux://agent/<harness>/<session>` or its cmux.com
    /// form), on this Mac or a peer it mirrors: `_acpmux/resolve {query}`, which reads the link
    /// itself (hub/locate.rs, agent_link.rs). Nil when acpmux lists no such session, which is
    /// someone else's, or one that never ran under acpmux.
    @concurrent public func linked(_ link: String, deadline: Duration = AcpmuxEnvironment.answerDeadline) async throws -> String? {
        let result: [String: Any]
        do {
            result = try await AcpmuxStatusClient.call(socketPath: socketPath, method: "_acpmux/resolve",
                                                       params: ["query": link], deadline: deadline, detailed: true)
        } catch let error as AcpmuxRPCError where AcpmuxStatusClient.shouldTreatLegacyResolveFailureAsMissing(error) {
            return nil
        }
        return Self.linkedSession(in: result)
    }

    /// The session id `_acpmux/resolve`'s answer names first, or nil.
    static func linkedSession(in result: [String: Any]) -> String? {
        ((result["session"] as? [String: Any])?["sessionId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    static func chat(_ id: String, in summary: [String: Any]) -> (chat: Chat, peer: String?)? {
        guard summary["sessionId"] as? String == id else { return nil }
        let name = summary["name"] as? String ?? id
        let title = (summary["title"] as? String).flatMap { $0.isEmpty || $0 == name ? nil : $0 }
            ?? String(name.split(separator: "/").last ?? Substring(name))
        let peer = (summary["peer"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return (Chat(id: id, title: title, harness: (summary["harness"] as? String).flatMap { $0.isEmpty ? nil : $0 }), peer)
    }

    /// Compatibility parser for a list result used by older callers and tests.
    static func session(_ id: String, in result: [String: Any]) -> (chat: Chat, peer: String?)? {
        guard let summary = (result["sessions"] as? [[String: Any]] ?? []).first(where: { $0["sessionId"] as? String == id }) else { return nil }
        return chat(id, in: summary)
    }

    /// A `_acpmux/sessions` page (`{sessions: [summary], nextCursor}`), keeping only `peer`'s closed
    /// chats: a daemon from before the `peer`/`status` filters ignores them and pages everything. A
    /// chat's title is its own title when it has one, else the last part of its `<peer>/<name>` name.
    static func page(_ result: [String: Any], peer: String) -> Page {
        let chats: [Chat] = (result["sessions"] as? [[String: Any]] ?? []).compactMap { summary in
            guard let id = summary["sessionId"] as? String, !id.isEmpty,
                  summary["peer"] as? String == peer, summary["status"] as? String == "closed" else { return nil }
            let name = summary["name"] as? String ?? id
            let title = (summary["title"] as? String).flatMap { $0.isEmpty || $0 == name ? nil : $0 }
                ?? String(name.split(separator: "/").last ?? Substring(name))
            return Chat(id: id, title: title, harness: (summary["harness"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        }
        return Page(chats: chats, next: (result["nextCursor"] as? String).flatMap { $0.isEmpty ? nil : $0 })
    }
}
