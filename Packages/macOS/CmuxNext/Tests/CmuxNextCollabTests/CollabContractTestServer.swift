import CmuxNextCollab
import Foundation

/// In-memory actor implementation of the exact `/v1/collab` HTTP + WebSocket contract (`contract.md` §1–§5),
/// used by `CollabContractProofTests` to prove every multi-user, reconnect, revocation, unauthorized-third-user,
/// local-private, and idempotency invariant deterministically.
actor CollabContractTestServer {
    struct Principal: Sendable {
        var tenantID: String
        var userID: String
    }

    private struct WorkspaceRecord {
        var tenantID: String
        var workspaceID: String
        var remoteWorkspaceID: String
        var ownerUserID: String
        var displayName: String
        var createdAt: String
        var memberEpoch: Int
    }

    private struct ShareRecord {
        var workspaceID: String
        var userID: String
        var role: CollabWorkspaceRole
        var memberEpoch: Int
        var createdAt: String
        var revokedAt: String?
    }

    private struct ChannelRecord {
        var workspaceID: String
        var channelID: String
        var name: String
        var createdAt: String
    }

    private struct StoredEvent {
        var seq: Int64
        var eventID: String
        var idempotencyKey: String
        var kind: String
        var actorID: String
        var body: [String: Any]
        var bodyCanonical: String
        var createdAt: String
    }

    private struct ShareIdempotency {
        var role: CollabWorkspaceRole
        var row: ShareRecord
    }

    var collabEnabled = true
    var storeTouchCount = 0
    private var tokens: [String: Principal] = [:]
    private var knownRemoteInventory: [String: WorkspaceRecord] = [:]
    private var workspaces: [String: WorkspaceRecord] = [:]
    private var shares: [String: [String: ShareRecord]] = [:]
    private var shareIdempotency: [String: ShareIdempotency] = [:]
    private var channels: [String: [ChannelRecord]] = [:]
    private var events: [String: [StoredEvent]] = [:]
    private var sockets: [UUID: (workspaceID: String, channelID: String, userID: String, conn: FakeRoomConnection)] = [:]

    init(startEmpty: Bool = false) {
        tokens = [
            "tok_user_a": Principal(tenantID: "tenant_1", userID: "user_a"),
            "tok_user_b": Principal(tenantID: "tenant_1", userID: "user_b"),
            "tok_user_c": Principal(tenantID: "tenant_1", userID: "user_c"),
        ]
        let ws = WorkspaceRecord(
            tenantID: "tenant_1",
            workspaceID: "remote_ws_01",
            remoteWorkspaceID: "remote_ws_01",
            ownerUserID: "user_a",
            displayName: "Example workspace",
            createdAt: "2026-12-18T20:00:00.000Z",
            memberEpoch: 0
        )
        knownRemoteInventory["remote_ws_01"] = ws
        if !startEmpty {
            var active = ws
            active.memberEpoch = 1
            workspaces["remote_ws_01"] = active
            shares["remote_ws_01"] = [
                "user_a": ShareRecord(
                    workspaceID: "remote_ws_01",
                    userID: "user_a",
                    role: .owner,
                    memberEpoch: 1,
                    createdAt: "2026-12-18T20:00:00.000Z",
                    revokedAt: nil
                ),
            ]
        }
    }

    func setCollabEnabled(_ enabled: Bool) {
        collabEnabled = enabled
    }

    nonisolated func makeTransport() -> any CollabHTTPTransport {
        ServerHTTPTransport(server: self)
    }

    nonisolated func makeConnector(token: String) -> any CollabSocketConnector {
        ServerSocketConnector(server: self, token: token)
    }

    func handleHTTP(_ request: URLRequest) -> (status: Int, data: Data) {
        guard collabEnabled else {
            return jsonError(404, code: "collab.not_found", message: "Not found")
        }
        guard let principal = authenticate(request.value(forHTTPHeaderField: "Authorization")) else {
            return jsonError(401, code: "auth.unauthenticated", message: "Missing or invalid bearer token")
        }
        storeTouchCount += 1
        guard let url = request.url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return jsonError(400, code: "collab.invalid_request", message: "Invalid URL")
        }
        let method = request.httpMethod ?? "GET"
        let parts = components.path.split(separator: "/").map(String.init)
        // Expected prefix: v1 / collab / workspaces ...
        guard parts.count >= 3, parts[0] == "v1", parts[1] == "collab", parts[2] == "workspaces" else {
            return jsonError(404, code: "collab.not_found", message: "Route not found")
        }
        if parts.count == 3 && method == "GET" {
            return handleListWorkspaces(principal: principal)
        }
        let workspaceID = parts[3]
        if workspaceID.hasPrefix("local_") || workspaceID == "local" {
            return jsonError(403, code: "collab.local_private", message: "Local workspaces are private")
        }
        if parts.count == 5 && parts[4] == "shares" && method == "POST" {
            return handleShare(workspaceID: workspaceID, principal: principal, body: request.httpBody)
        }
        if parts.count == 6 && parts[4] == "shares" && method == "DELETE" {
            return handleRevoke(workspaceID: workspaceID, targetUserID: parts[5], principal: principal)
        }
        if parts.count == 5 && parts[4] == "channels" && method == "GET" {
            return handleListChannels(workspaceID: workspaceID, principal: principal)
        }
        if parts.count == 5 && parts[4] == "channels" && method == "POST" {
            return handleCreateChannel(workspaceID: workspaceID, principal: principal, body: request.httpBody)
        }
        if parts.count == 7 && parts[4] == "channels" && parts[6] == "events" {
            let channelID = parts[5]
            if method == "GET" {
                let after = components.queryItems?.first(where: { $0.name == "after" })?.value.flatMap(Int64.init) ?? 0
                let limit = components.queryItems?.first(where: { $0.name == "limit" })?.value.flatMap(Int.init) ?? 100
                return handleBackfill(workspaceID: workspaceID, channelID: channelID, principal: principal, after: after, limit: limit)
            }
            if method == "POST" {
                return handleAppend(workspaceID: workspaceID, channelID: channelID, principal: principal, body: request.httpBody)
            }
        }
        return jsonError(404, code: "collab.not_found", message: "Unknown collab path")
    }

    func openWebSocket(token: String, workspaceID: String, channelID: String, afterSeq: Int64) throws -> any CollabSocketConnection {
        guard collabEnabled else {
            throw CollabError.server(status: 404, code: .notFound, rawCode: "collab.not_found", message: "Disabled")
        }
        guard let principal = authenticate("Bearer \(token)") else {
            throw CollabError.server(status: 401, code: .unauthenticated, rawCode: "auth.unauthenticated", message: "Unauthenticated")
        }
        guard let ws = workspaces[workspaceID], ws.tenantID == principal.tenantID,
              let share = activeShare(workspaceID: workspaceID, userID: principal.userID),
              (channels[workspaceID] ?? []).contains(where: { $0.channelID == channelID }) else {
            throw CollabError.server(status: 404, code: .notFound, rawCode: "collab.not_found", message: "Not visible")
        }
        let socketID = UUID()
        let roomKey = "\(workspaceID):\(channelID)"
        let conn = FakeRoomConnection(
            onSend: { [weak self] text in
                await self?.handleWSClientFrame(socketID: socketID, workspaceID: workspaceID, channelID: channelID, principal: principal, text: text)
            },
            onClose: { [weak self] in
                await self?.socketClosed(socketID: socketID, workspaceID: workspaceID, channelID: channelID, userID: principal.userID)
            }
        )
        sockets[socketID] = (workspaceID, channelID, principal.userID, conn)
        let nextSeq = ((events[roomKey] ?? []).last?.seq ?? 0) + 1
        conn.push(serialize([
            "v": 1, "t": "hello",
            "workspace_id": workspaceID, "channel_id": channelID,
            "member_epoch": share.memberEpoch, "next_seq": nextSeq,
        ]))
        // Send current presence of active sockets in this room.
        for (_, peer) in sockets where peer.workspaceID == workspaceID && peer.channelID == channelID {
            conn.push(serialize(["v": 1, "t": "presence", "user_id": peer.userID, "state": "online"]))
        }
        // Broadcast new user's presence to existing peers.
        for (id, peer) in sockets where id != socketID && peer.workspaceID == workspaceID && peer.channelID == channelID {
            peer.conn.push(serialize(["v": 1, "t": "presence", "user_id": principal.userID, "state": "online"]))
        }
        // Stream missed events strictly after `afterSeq`.
        if afterSeq > 0 {
            for ev in (events[roomKey] ?? []) where ev.seq > afterSeq {
                conn.push(serialize(eventFrameDict(ev)))
            }
        }
        return conn
    }

    private func handleWSClientFrame(socketID: UUID, workspaceID: String, channelID: String, principal: Principal, text: String) {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let type = obj["t"] as? String else { return }
        guard let share = activeShare(workspaceID: workspaceID, userID: principal.userID) else {
            if let entry = sockets.removeValue(forKey: socketID) {
                entry.conn.push(serialize(["v": 1, "t": "revoked", "reason": "membership_revoked", "member_epoch": workspaces[workspaceID]?.memberEpoch ?? 0]))
                entry.conn.failWithClose(code: 1008)
            }
            return
        }
        if type == "presence", let state = obj["state"] as? String {
            for (_, peer) in sockets where peer.workspaceID == workspaceID && peer.channelID == channelID {
                peer.conn.push(serialize(["v": 1, "t": "presence", "user_id": principal.userID, "state": state]))
            }
            return
        }
        if type == "append" {
            // contract.md §4: durable events commit via HTTP POST /events; WS append frames are rejected.
            sockets[socketID]?.conn.push(serialize([
                "v": 1, "t": "error",
                "code": "collab.append_via_http",
                "message": "durable events use POST /events",
            ]))
        }
    }

    private func socketClosed(socketID: UUID, workspaceID: String, channelID: String, userID: String) {
        sockets.removeValue(forKey: socketID)
        for (_, peer) in sockets where peer.workspaceID == workspaceID && peer.channelID == channelID {
            peer.conn.push(serialize(["v": 1, "t": "presence", "user_id": userID, "state": "offline"]))
        }
    }

    private func handleListWorkspaces(principal: Principal) -> (Int, Data) {
        var result: [[String: Any]] = []
        for ws in workspaces.values where ws.tenantID == principal.tenantID {
            guard let share = activeShare(workspaceID: ws.workspaceID, userID: principal.userID) else { continue }
            result.append([
                "workspace_id": ws.workspaceID,
                "remote_workspace_id": ws.remoteWorkspaceID,
                "display_name": ws.displayName,
                "role": share.role.rawValue,
                "member_epoch": ws.memberEpoch,
                "created_at": ws.createdAt,
            ])
        }
        return jsonOK(200, ["workspaces": result])
    }

    private func handleShare(workspaceID: String, principal: Principal, body: Data?) -> (Int, Data) {
        // Support first remote share from empty state: promote known remote workspace into active collab table.
        var ws: WorkspaceRecord
        if let existing = workspaces[workspaceID] {
            ws = existing
        } else if let known = knownRemoteInventory[workspaceID] {
            ws = known
        } else {
            return jsonError(404, code: "collab.not_found", message: "Workspace not found")
        }
        guard ws.tenantID == principal.tenantID else {
            return jsonError(404, code: "collab.not_found", message: "Workspace not found")
        }
        guard ws.ownerUserID == principal.userID else {
            return jsonError(403, code: "collab.forbidden", message: "Owner only")
        }
        guard let body, let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let targetUser = obj["user_id"] as? String, !targetUser.isEmpty,
              let roleRaw = obj["role"] as? String,
              let role = CollabWorkspaceRole(rawValue: roleRaw),
              let key = obj["idempotency_key"] as? String, !key.isEmpty else {
            return jsonError(400, code: "collab.invalid_request", message: "Invalid share request")
        }
        // contract.md §1 & §3: malformed, self-share, and owner-role requests are rejected without provisioning.
        guard role == .editor || role == .viewer, targetUser != principal.userID else {
            return jsonError(400, code: "collab.invalid_request", message: "Cannot self-share or assign owner role")
        }
        let idemKey = "\(ws.tenantID):\(workspaceID):share:\(targetUser):\(key)"
        if let prev = shareIdempotency[idemKey] {
            if prev.role != role {
                return jsonError(409, code: "collab.idempotency_conflict", message: "Idempotency key reused with different role")
            }
            return jsonOK(201, shareDict(prev.row))
        }
        // Increment member_epoch monotonically on every new share or regrant (never constant).
        ws.memberEpoch += 1
        workspaces[workspaceID] = ws
        if shares[workspaceID]?[ws.ownerUserID] == nil {
            shares[workspaceID, default: [:]][ws.ownerUserID] = ShareRecord(
                workspaceID: workspaceID, userID: ws.ownerUserID, role: .owner,
                memberEpoch: ws.memberEpoch, createdAt: ws.createdAt, revokedAt: nil
            )
        }
        let row = ShareRecord(
            workspaceID: workspaceID, userID: targetUser, role: role,
            memberEpoch: ws.memberEpoch, createdAt: "2026-12-18T20:01:00.000Z", revokedAt: nil
        )
        shares[workspaceID, default: [:]][targetUser] = row
        shareIdempotency[idemKey] = ShareIdempotency(role: role, row: row)
        return jsonOK(201, shareDict(row))
    }

    private func handleRevoke(workspaceID: String, targetUserID: String, principal: Principal) -> (Int, Data) {
        guard var ws = workspaces[workspaceID], ws.tenantID == principal.tenantID else {
            return jsonError(404, code: "collab.not_found", message: "Workspace not found")
        }
        guard ws.ownerUserID == principal.userID else {
            return jsonError(403, code: "collab.forbidden", message: "Owner only")
        }
        ws.memberEpoch += 1
        workspaces[workspaceID] = ws
        if var existing = shares[workspaceID]?[targetUserID] {
            existing.revokedAt = "2026-12-18T20:05:00.000Z"
            existing.memberEpoch = ws.memberEpoch
            shares[workspaceID]?[targetUserID] = existing
        }
        let revokedIDs = sockets.filter { $0.value.workspaceID == workspaceID && $0.value.userID == targetUserID }.map(\.key)
        for id in revokedIDs {
            if let entry = sockets.removeValue(forKey: id) {
                entry.conn.push(serialize(["v": 1, "t": "revoked", "reason": "membership_revoked", "member_epoch": ws.memberEpoch]))
                entry.conn.failWithClose(code: 1008)
            }
        }
        return jsonOK(200, [
            "workspace_id": workspaceID, "user_id": targetUserID, "revoked": true, "member_epoch": ws.memberEpoch,
        ])
    }

    private func handleListChannels(workspaceID: String, principal: Principal) -> (Int, Data) {
        guard let ws = workspaces[workspaceID], ws.tenantID == principal.tenantID,
              activeShare(workspaceID: workspaceID, userID: principal.userID) != nil else {
            return jsonError(404, code: "collab.not_found", message: "Workspace not visible")
        }
        let list = (channels[workspaceID] ?? []).map { ["channel_id": $0.channelID, "name": $0.name, "created_at": $0.createdAt] }
        return jsonOK(200, ["channels": list])
    }

    private func handleCreateChannel(workspaceID: String, principal: Principal, body: Data?) -> (Int, Data) {
        guard let ws = workspaces[workspaceID], ws.tenantID == principal.tenantID,
              let share = activeShare(workspaceID: workspaceID, userID: principal.userID) else {
            return jsonError(404, code: "collab.not_found", message: "Workspace not visible")
        }
        guard share.role.canAppend else {
            return jsonError(403, code: "collab.forbidden", message: "Viewer cannot create channels")
        }
        guard let body, let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let name = obj["name"] as? String, !name.isEmpty, name.count <= 80 else {
            return jsonError(400, code: "collab.invalid_request", message: "Invalid channel name")
        }
        let channelID = "chan_\(name)"
        let record = ChannelRecord(workspaceID: workspaceID, channelID: channelID, name: name, createdAt: "2026-12-18T20:00:00.000Z")
        var list = channels[workspaceID] ?? []
        if !list.contains(where: { $0.channelID == channelID }) { list.append(record) }
        channels[workspaceID] = list
        return jsonOK(201, ["channel_id": record.channelID, "name": record.name, "created_at": record.createdAt])
    }

    private func handleBackfill(workspaceID: String, channelID: String, principal: Principal, after: Int64, limit: Int) -> (Int, Data) {
        guard let ws = workspaces[workspaceID], ws.tenantID == principal.tenantID,
              activeShare(workspaceID: workspaceID, userID: principal.userID) != nil,
              (channels[workspaceID] ?? []).contains(where: { $0.channelID == channelID }) else {
            return jsonError(404, code: "collab.not_found", message: "Channel not visible")
        }
        let roomKey = "\(workspaceID):\(channelID)"
        let matching = (events[roomKey] ?? []).filter { $0.seq > after }
        let page = Array(matching.prefix(limit))
        let hasMore = matching.count > page.count
        let nextAfter = page.last?.seq ?? after
        return jsonOK(200, [
            "events": page.map(eventDict),
            "next_after": nextAfter,
            "has_more": hasMore,
        ])
    }

    private func handleAppend(workspaceID: String, channelID: String, principal: Principal, body: Data?) -> (Int, Data) {
        guard let ws = workspaces[workspaceID], ws.tenantID == principal.tenantID,
              let share = activeShare(workspaceID: workspaceID, userID: principal.userID),
              (channels[workspaceID] ?? []).contains(where: { $0.channelID == channelID }) else {
            return jsonError(404, code: "collab.not_found", message: "Channel not visible")
        }
        guard share.role.canAppend else {
            return jsonError(403, code: "collab.forbidden", message: "Viewer cannot append")
        }
        guard let body, let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let key = obj["idempotency_key"] as? String,
              let kind = obj["kind"] as? String,
              (kind == "message" || kind == "collaboration"),
              let eventBody = obj["body"] as? [String: Any] else {
            return jsonError(400, code: "collab.invalid_event", message: "Invalid event body")
        }
        let outcome = appendCanonical(workspaceID: workspaceID, channelID: channelID, principal: principal, key: key, kind: kind, body: eventBody)
        if outcome.conflict {
            return jsonError(409, code: "collab.idempotency_conflict", message: "Idempotency key reused with different payload")
        }
        guard let stored = outcome.stored else {
            return jsonError(400, code: "collab.invalid_event", message: "Rejected event")
        }
        return jsonOK(outcome.created ? 201 : 200, eventDict(stored))
    }

    private func appendCanonical(
        workspaceID: String,
        channelID: String,
        principal: Principal,
        key: String,
        kind: String,
        body: [String: Any]
    ) -> (stored: StoredEvent?, created: Bool, conflict: Bool) {
        let roomKey = "\(workspaceID):\(channelID)"
        let canonical = serialize(["kind": kind, "body": body])
        var list = events[roomKey] ?? []
        if let existing = list.first(where: { $0.idempotencyKey == key }) {
            if existing.bodyCanonical != canonical {
                return (nil, false, true)
            }
            return (existing, false, false)
        }
        let nextSeq = (list.last?.seq ?? 0) + 1
        let stored = StoredEvent(
            seq: nextSeq,
            eventID: "evt_\(nextSeq)",
            idempotencyKey: key,
            kind: kind,
            actorID: principal.userID,
            body: body,
            bodyCanonical: canonical,
            createdAt: "2026-12-18T20:03:00.000Z"
        )
        list.append(stored)
        events[roomKey] = list
        for (_, peer) in sockets where peer.workspaceID == workspaceID && peer.channelID == channelID {
            if activeShare(workspaceID: workspaceID, userID: peer.userID) != nil {
                peer.conn.push(serialize(eventFrameDict(stored)))
            }
        }
        return (stored, true, false)
    }

    private func authenticate(_ header: String?) -> Principal? {
        guard let header, header.hasPrefix("Bearer ") else { return nil }
        let token = String(header.dropFirst("Bearer ".count))
        return tokens[token]
    }

    private func activeShare(workspaceID: String, userID: String) -> ShareRecord? {
        guard let share = shares[workspaceID]?[userID], share.revokedAt == nil else { return nil }
        return share
    }

    private func shareDict(_ row: ShareRecord) -> [String: Any] {
        var dict: [String: Any] = [
            "workspace_id": row.workspaceID, "user_id": row.userID,
            "role": row.role.rawValue, "member_epoch": row.memberEpoch, "created_at": row.createdAt,
        ]
        dict["revoked_at"] = row.revokedAt ?? NSNull()
        return dict
    }

    private func eventDict(_ ev: StoredEvent) -> [String: Any] {
        [
            "seq": ev.seq, "event_id": ev.eventID, "idempotency_key": ev.idempotencyKey,
            "kind": ev.kind, "actor_id": ev.actorID, "body": ev.body, "created_at": ev.createdAt,
        ]
    }

    private func eventFrameDict(_ ev: StoredEvent) -> [String: Any] {
        var dict = eventDict(ev)
        dict["v"] = 1
        dict["t"] = "event"
        return dict
    }

    private func serialize(_ obj: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    private func jsonOK(_ status: Int, _ obj: [String: Any]) -> (Int, Data) {
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data()
        return (status, data)
    }

    private func jsonError(_ status: Int, code: String, message: String) -> (Int, Data) {
        jsonOK(status, ["code": code, "message": message])
    }
}

private nonisolated struct ServerHTTPTransport: CollabHTTPTransport {
    let server: CollabContractTestServer
    func send(_ request: URLRequest) async throws -> (status: Int, data: Data) {
        await server.handleHTTP(request)
    }
}

private nonisolated struct ServerSocketConnector: CollabSocketConnector {
    let server: CollabContractTestServer
    let token: String
    func connect(workspaceID: String, channelID: String, afterSeq: Int64) async throws -> any CollabSocketConnection {
        try await server.openWebSocket(token: token, workspaceID: workspaceID, channelID: channelID, afterSeq: afterSeq)
    }
}
