import CmuxNextCollab
import Foundation

/// In-memory Section 9 `/v1/collab/projects` + workspace share contract server matching Astra's `ProjectRouter`
/// (`contract.md` §9): independent per-project and per-workspace ACLs, `chief_context` as `String | null`,
/// separate channels/links/threads, per-workspace event & WebSocket rooms, live revocation, and epoch-3 regrant.
actor CollabProjectTestServer {
    struct ProjectRecord {
        var id: String
        var name: String
        var chiefContext: String?
        var ownerUserID: String
        var createdAt: String
    }

    struct ChannelRecord {
        var id: String
        var projectID: String
        var name: String
        var chiefContext: String?
        var createdAt: String
    }

    struct ThreadRecord {
        var id: String
        var projectID: String
        var channelID: String
        var subject: String
        var createdAt: String
    }

    struct MemberRow {
        var userID: String
        var role: String
        var memberEpoch: Int
        var createdAt: String
        var revokedAt: String?
    }

    struct EventRow {
        var seq: Int64
        var eventID: String
        var idempotencyKey: String
        var kind: String
        var actorID: String
        var projectID: String
        var channelID: String
        var threadID: String
        var workspaceID: String
        var body: [String: Any]
        var createdAt: String
    }

    private let tokens: [String: String] = [
        "tok_user_a": "user_a",
        "tok_user_b": "user_b",
        "tok_user_c": "user_c",
    ]

    private var remoteOwners: [String: String] = [
        "remote_ws_01": "user_a",
        "remote_ws_02": "user_a",
    ]
    private var projects: [String: ProjectRecord] = [:]
    private var projectMembers: [String: [String: MemberRow]] = [:]
    private var workspaceShares: [String: [String: MemberRow]] = [:]
    private var channels: [String: [ChannelRecord]] = [:]
    private var links: [String: [String]] = [:] // "\(projectID)::\(channelID)" -> [workspaceID]
    private var threads: [String: [ThreadRecord]] = [:] // "\(projectID)::\(channelID)"
    private var events: [String: [EventRow]] = [:] // "\(projectID)::\(channelID)::\(threadID)::\(workspaceID)"
    private var openRooms: [String: [(userID: String, connection: FakeRoomConnection)]] = [:]
    private(set) var storeCallCount = 0

    nonisolated func makeTransport() -> any CollabHTTPTransport { ServerTransport(server: self) }
    nonisolated func makeConnector(token: String) -> any CollabSocketConnector { ServerConnector(server: self, token: token) }

    func handleHTTP(_ request: URLRequest) -> (status: Int, data: Data) {
        guard let url = request.url, let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return err(400, "collab.invalid_request", "invalid url")
        }
        let path = comps.path
        guard let auth = request.value(forHTTPHeaderField: "Authorization"), auth.hasPrefix("Bearer "),
              let actor = tokens[String(auth.dropFirst("Bearer ".count))] else {
            return err(401, "auth.unauthenticated", "invalid token")
        }
        let method = request.httpMethod ?? "GET"
        let segs = path.split(separator: "/").map(String.init)
        guard segs.count >= 3, segs[0] == "v1", segs[1] == "collab" else {
            return err(404, "collab.not_found", "route not found")
        }
        let query = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).compactMap { q in q.value.map { (q.name, $0) } })
        if let wsQuery = query["workspace_id"], wsQuery.hasPrefix("local_") {
            return err(403, "collab.local_private", "local workspaces are private")
        }
        storeCallCount += 1

        if segs[2] == "workspaces" {
            return handleWorkspaceRoute(method: method, segs: segs, actor: actor, body: request.httpBody)
        }
        if segs[2] == "projects" {
            return handleProjectRoute(method: method, segs: segs, actor: actor, query: query, body: request.httpBody)
        }
        return err(404, "collab.not_found", "unknown collab route")
    }

    func openSocket(token: String, target: CollabRoomTarget, afterSeq: Int64) throws -> any CollabSocketConnection {
        guard let actor = tokens[token] else { throw CollabError.unauthenticated }
        guard case let .projectThread(projectID, channelID, threadID, workspaceID) = target else {
            throw CollabError.server(status: 404, code: .notFound, rawCode: "collab.not_found", message: "use section 9 route")
        }
        if workspaceID.hasPrefix("local_") { throw CollabError.localWorkspacePrivate }
        storeCallCount += 1
        guard let projMember = activeProjectMember(projectID: projectID, userID: actor),
              let wsMember = activeWorkspaceShare(workspaceID: workspaceID, userID: actor),
              (links["\(projectID)::\(channelID)"] ?? []).contains(workspaceID) else {
            throw CollabError.server(status: 404, code: .notFound, rawCode: "collab.not_found", message: "not authorized for room")
        }
        let roomKey = "\(projectID)::\(channelID)::\(threadID)::\(workspaceID)"
        let conn = FakeRoomConnection()
        openRooms[roomKey, default: []].append((actor, conn))
        let existing = (events[roomKey] ?? []).filter { $0.seq > afterSeq }
        let nextSeq = (events[roomKey]?.last?.seq ?? 0) + 1
        let epoch = max(projMember.memberEpoch, wsMember.memberEpoch)
        conn.pushServerFrame(jsonString(["v": 1, "t": "hello", "workspace_id": workspaceID, "channel_id": channelID, "member_epoch": epoch, "next_seq": nextSeq]))
        for row in existing {
            conn.pushServerFrame(jsonString(eventFrame(row)))
        }
        return conn
    }

    // MARK: - Routes

    private func handleWorkspaceRoute(method: String, segs: [String], actor: String, body: Data?) -> (Int, Data) {
        if segs.count == 3, method == "GET" {
            let list: [[String: Any]] = workspaceShares.compactMap { wsID, shares in
                guard let row = shares[actor], row.revokedAt == nil else { return nil }
                return ["workspace_id": wsID, "remote_workspace_id": wsID, "display_name": wsID, "role": row.role, "member_epoch": row.memberEpoch, "created_at": row.createdAt]
            }
            return ok(200, ["workspaces": list])
        }
        if segs.count >= 5, segs[4] == "shares" {
            let wsID = segs[3]
            if wsID.hasPrefix("local_") { return err(403, "collab.local_private", "local workspaces are private") }
            guard remoteOwners[wsID] == actor else { return err(403, "collab.forbidden", "owner only") }
            ensureOwnerWorkspaceShare(wsID: wsID, owner: actor)
            if method == "POST", segs.count == 5, let obj = parseJSON(body),
               let targetUser = obj["user_id"] as? String, let role = obj["role"] as? String {
                guard role == "editor" || role == "viewer" else { return err(400, "collab.invalid_request", "role must be viewer or editor") }
                let prevEpoch = workspaceShares[wsID]?[targetUser]?.memberEpoch ?? 0
                let epoch = prevEpoch == 0 ? 1 : prevEpoch + 1
                let row = MemberRow(userID: targetUser, role: role, memberEpoch: epoch, createdAt: "2026-12-18T21:00:00.000Z", revokedAt: nil)
                workspaceShares[wsID, default: [:]][targetUser] = row
                return ok(201, ["workspace_id": wsID, "user_id": targetUser, "role": role, "member_epoch": epoch, "created_at": row.createdAt, "revoked_at": NSNull()])
            }
            if method == "DELETE", segs.count == 6 {
                let targetUser = segs[5]
                let nextEpoch = (workspaceShares[wsID]?[targetUser]?.memberEpoch ?? 1) + 1
                workspaceShares[wsID]?[targetUser]?.revokedAt = "2026-12-18T21:05:00.000Z"
                workspaceShares[wsID]?[targetUser]?.memberEpoch = nextEpoch
                revokeOpenSockets(matchingWorkspaceID: wsID, userID: targetUser, epoch: nextEpoch)
                return ok(200, ["workspace_id": wsID, "user_id": targetUser, "revoked": true, "member_epoch": nextEpoch])
            }
        }
        return err(404, "collab.not_found", "workspace route not found")
    }

    private func handleProjectRoute(method: String, segs: [String], actor: String, query: [String: String], body: Data?) -> (Int, Data) {
        if segs.count == 3, method == "GET" {
            let list: [[String: Any]] = projects.values.compactMap { project in
                guard let m = activeProjectMember(projectID: project.id, userID: actor) else { return nil }
                return projectJSON(project, member: m)
            }
            return ok(200, ["projects": list])
        }
        if segs.count == 3, method == "POST", let obj = parseJSON(body), let name = obj["name"] as? String {
            let id = (obj["project_id"] as? String) ?? "proj_\(projects.count + 1)"
            let chief = obj["chief_context"] as? String
            let rec = ProjectRecord(id: id, name: name, chiefContext: chief, ownerUserID: actor, createdAt: "2026-12-18T21:00:00.000Z")
            let owner = MemberRow(userID: actor, role: "owner", memberEpoch: 1, createdAt: rec.createdAt, revokedAt: nil)
            projects[id] = rec
            projectMembers[id, default: [:]][actor] = owner
            return ok(201, projectJSON(rec, member: owner))
        }
        guard segs.count >= 5 else { return err(404, "collab.not_found", "project route not found") }
        let projectID = segs[3]
        if segs[4] == "members" { return handleProjectMembers(method: method, projectID: projectID, segs: segs, actor: actor, body: body) }
        guard let projMember = activeProjectMember(projectID: projectID, userID: actor) else {
            return err(404, "collab.not_found", "project not visible")
        }
        if segs[4] == "channels", segs.count == 5 {
            if method == "GET" {
                let list = (channels[projectID] ?? []).map(channelJSON)
                return ok(200, ["channels": list])
            }
            if method == "POST", projMember.role != "viewer", let obj = parseJSON(body), let name = obj["name"] as? String {
                let id = (obj["channel_id"] as? String) ?? "chan_\((channels[projectID]?.count ?? 0) + 1)"
                let rec = ChannelRecord(id: id, projectID: projectID, name: name, chiefContext: obj["chief_context"] as? String, createdAt: "2026-12-18T21:00:00.000Z")
                channels[projectID, default: []].append(rec)
                return ok(201, channelJSON(rec))
            }
            return err(403, "collab.forbidden", "cannot create channel")
        }
        if segs.count >= 7, segs[4] == "channels" {
            let channelID = segs[5]
            let sub = segs[6]
            if sub == "workspaces" {
                return handleChannelWorkspaces(method: method, projectID: projectID, channelID: channelID, segs: segs, actor: actor)
            }
            if sub == "threads", segs.count == 7 {
                return handleThreads(method: method, projectID: projectID, channelID: channelID, projMember: projMember, body: body)
            }
            if sub == "threads", segs.count == 9, segs[8] == "events" {
                return handleThreadEvents(method: method, projectID: projectID, channelID: channelID, threadID: segs[7], actor: actor, projMember: projMember, query: query, body: body)
            }
        }
        return err(404, "collab.not_found", "project subroute not found")
    }

    private func handleProjectMembers(method: String, projectID: String, segs: [String], actor: String, body: Data?) -> (Int, Data) {
        guard projects[projectID]?.ownerUserID == actor else { return err(403, "collab.forbidden", "owner only") }
        if method == "POST", segs.count == 5, let obj = parseJSON(body),
           let targetUser = obj["user_id"] as? String, let role = obj["role"] as? String {
            guard role == "editor" || role == "viewer" else { return err(400, "collab.invalid_request", "invalid role") }
            let prev = projectMembers[projectID]?[targetUser]?.memberEpoch ?? 0
            let epoch = prev == 0 ? 1 : prev + 1
            let row = MemberRow(userID: targetUser, role: role, memberEpoch: epoch, createdAt: "2026-12-18T21:01:00.000Z", revokedAt: nil)
            projectMembers[projectID, default: [:]][targetUser] = row
            return ok(201, ["project_id": projectID, "user_id": targetUser, "role": role, "member_epoch": epoch, "created_at": row.createdAt, "revoked_at": NSNull()])
        }
        if method == "DELETE", segs.count == 6 {
            let targetUser = segs[5]
            let nextEpoch = (projectMembers[projectID]?[targetUser]?.memberEpoch ?? 1) + 1
            projectMembers[projectID]?[targetUser]?.revokedAt = "2026-12-18T21:05:00.000Z"
            projectMembers[projectID]?[targetUser]?.memberEpoch = nextEpoch
            revokeOpenSockets(matchingProjectID: projectID, userID: targetUser, epoch: nextEpoch)
            return ok(200, ["project_id": projectID, "user_id": targetUser, "revoked": true, "member_epoch": nextEpoch])
        }
        return err(400, "collab.invalid_request", "bad member request")
    }

    private func handleChannelWorkspaces(method: String, projectID: String, channelID: String, segs: [String], actor: String) -> (Int, Data) {
        let key = "\(projectID)::\(channelID)"
        if method == "GET", segs.count == 7 {
            let visible: [[String: Any]] = (links[key] ?? []).compactMap { wsID in
                guard let share = activeWorkspaceShare(workspaceID: wsID, userID: actor) else { return nil }
                return ["project_id": projectID, "channel_id": channelID, "workspace_id": wsID, "remote_workspace_id": wsID, "display_name": wsID, "role": share.role, "member_epoch": share.memberEpoch, "created_at": share.createdAt]
            }
            return ok(200, ["workspaces": visible])
        }
        if method == "POST", segs.count == 8 {
            let wsID = segs[7]
            if wsID.hasPrefix("local_") { return err(403, "collab.local_private", "local workspaces are private") }
            guard projects[projectID]?.ownerUserID == actor, remoteOwners[wsID] == actor else { return err(403, "collab.forbidden", "owner only") }
            ensureOwnerWorkspaceShare(wsID: wsID, owner: actor)
            if !(links[key] ?? []).contains(wsID) { links[key, default: []].append(wsID) }
            return ok(201, ["project_id": projectID, "channel_id": channelID, "workspace_id": wsID, "remote_workspace_id": wsID, "display_name": wsID, "role": "owner", "member_epoch": 1, "created_at": "2026-12-18T21:00:00.000Z"])
        }
        if method == "DELETE", segs.count == 8 {
            links[key]?.removeAll { $0 == segs[7] }
            return ok(200, ["unlinked": true])
        }
        return err(404, "collab.not_found", "workspace link route not found")
    }

    private func handleThreads(method: String, projectID: String, channelID: String, projMember: MemberRow, body: Data?) -> (Int, Data) {
        let key = "\(projectID)::\(channelID)"
        if method == "GET" {
            let list = (threads[key] ?? []).map { ["thread_id": $0.id, "project_id": $0.projectID, "channel_id": $0.channelID, "subject": $0.subject, "created_at": $0.createdAt] }
            return ok(200, ["threads": list])
        }
        if method == "POST", projMember.role != "viewer", let obj = parseJSON(body), let subject = obj["subject"] as? String {
            let id = (obj["thread_id"] as? String) ?? "thr_\((threads[key]?.count ?? 0) + 1)"
            let rec = ThreadRecord(id: id, projectID: projectID, channelID: channelID, subject: subject, createdAt: "2026-12-18T21:00:00.000Z")
            threads[key, default: []].append(rec)
            return ok(201, ["thread_id": rec.id, "project_id": rec.projectID, "channel_id": rec.channelID, "subject": rec.subject, "created_at": rec.createdAt])
        }
        return err(403, "collab.forbidden", "cannot create thread")
    }

    private func handleThreadEvents(method: String, projectID: String, channelID: String, threadID: String, actor: String, projMember: MemberRow, query: [String: String], body: Data?) -> (Int, Data) {
        guard let wsID = query["workspace_id"], !wsID.isEmpty else { return err(400, "collab.invalid_request", "workspace_id required") }
        guard let wsShare = activeWorkspaceShare(workspaceID: wsID, userID: actor),
              (links["\(projectID)::\(channelID)"] ?? []).contains(wsID) else {
            return err(404, "collab.not_found", "workspace link not authorized")
        }
        let roomKey = "\(projectID)::\(channelID)::\(threadID)::\(wsID)"
        if method == "GET" {
            let after = Int64(query["after"] ?? "0") ?? 0
            let filtered = (events[roomKey] ?? []).filter { $0.seq > after }
            return ok(200, ["events": filtered.map(eventJSON), "next_after": filtered.last?.seq ?? after, "has_more": false])
        }
        if method == "POST" {
            guard projMember.role != "viewer", wsShare.role != "viewer" else { return err(403, "collab.forbidden", "viewer cannot append") }
            guard let obj = parseJSON(body), let key = obj["idempotency_key"] as? String,
                  let kind = obj["kind"] as? String, let evBody = obj["body"] as? [String: Any] else {
                return err(400, "collab.invalid_event", "malformed event")
            }
            if let existing = (events[roomKey] ?? []).first(where: { $0.idempotencyKey == key }) {
                if existing.kind == kind && jsonString(existing.body) == jsonString(evBody) {
                    return ok(200, eventJSON(existing))
                }
                return err(409, "collab.idempotency_conflict", "idempotency conflict")
            }
            let nextSeq = (events[roomKey]?.last?.seq ?? 0) + 1
            let row = EventRow(seq: nextSeq, eventID: "evt_\(nextSeq)", idempotencyKey: key, kind: kind, actorID: actor, projectID: projectID, channelID: channelID, threadID: threadID, workspaceID: wsID, body: evBody, createdAt: "2026-12-18T21:02:00.000Z")
            events[roomKey, default: []].append(row)
            let frame = jsonString(eventFrame(row))
            for peer in openRooms[roomKey] ?? [] where activeProjectMember(projectID: projectID, userID: peer.userID) != nil && activeWorkspaceShare(workspaceID: wsID, userID: peer.userID) != nil {
                peer.connection.pushServerFrame(frame)
            }
            return ok(201, eventJSON(row))
        }
        return err(405, "collab.invalid_request", "method not allowed")
    }

    private func ensureOwnerWorkspaceShare(wsID: String, owner: String) {
        if workspaceShares[wsID]?[owner] == nil {
            workspaceShares[wsID, default: [:]][owner] = MemberRow(userID: owner, role: "owner", memberEpoch: 1, createdAt: "2026-12-18T21:00:00.000Z", revokedAt: nil)
        }
    }

    private func activeProjectMember(projectID: String, userID: String) -> MemberRow? {
        guard let row = projectMembers[projectID]?[userID], row.revokedAt == nil else { return nil }
        return row
    }

    private func activeWorkspaceShare(workspaceID: String, userID: String) -> MemberRow? {
        guard let row = workspaceShares[workspaceID]?[userID], row.revokedAt == nil else { return nil }
        return row
    }

    private func revokeOpenSockets(matchingWorkspaceID wsID: String, userID: String, epoch: Int) {
        for (roomKey, peers) in openRooms where roomKey.hasSuffix("::\(wsID)") {
            for peer in peers where peer.userID == userID {
                peer.connection.pushServerFrame(jsonString(["v": 1, "t": "revoked", "reason": "membership_revoked", "member_epoch": epoch]))
                peer.connection.failReceive(with: CollabSocketClosed(code: 1008))
            }
            openRooms[roomKey]?.removeAll { $0.userID == userID }
        }
    }

    private func revokeOpenSockets(matchingProjectID projectID: String, userID: String, epoch: Int) {
        for (roomKey, peers) in openRooms where roomKey.hasPrefix("\(projectID)::") {
            for peer in peers where peer.userID == userID {
                peer.connection.pushServerFrame(jsonString(["v": 1, "t": "revoked", "reason": "membership_revoked", "member_epoch": epoch]))
                peer.connection.failReceive(with: CollabSocketClosed(code: 1008))
            }
            openRooms[roomKey]?.removeAll { $0.userID == userID }
        }
    }

    private func projectJSON(_ p: ProjectRecord, member: MemberRow) -> [String: Any] {
        ["project_id": p.id, "name": p.name, "chief_context": p.chiefContext ?? NSNull(), "role": member.role, "member_epoch": member.memberEpoch, "created_at": p.createdAt]
    }

    private func channelJSON(_ c: ChannelRecord) -> [String: Any] {
        ["channel_id": c.id, "project_id": c.projectID, "name": c.name, "chief_context": c.chiefContext ?? NSNull(), "created_at": c.createdAt]
    }

    private func eventJSON(_ e: EventRow) -> [String: Any] {
        ["seq": e.seq, "event_id": e.eventID, "idempotency_key": e.idempotencyKey, "kind": e.kind, "actor_id": e.actorID, "project_id": e.projectID, "channel_id": e.channelID, "thread_id": e.threadID, "workspace_id": e.workspaceID, "body": e.body, "created_at": e.createdAt]
    }

    private func eventFrame(_ e: EventRow) -> [String: Any] {
        var f = eventJSON(e); f["v"] = 1; f["t"] = "event"; return f
    }

    private func ok(_ status: Int, _ dict: [String: Any]) -> (Int, Data) { (status, Data(jsonString(dict).utf8)) }
    private func err(_ status: Int, _ code: String, _ message: String) -> (Int, Data) { ok(status, ["code": code, "message": message]) }
    private func parseJSON(_ data: Data?) -> [String: Any]? { data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
    private func jsonString(_ dict: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    private final class ServerTransport: CollabHTTPTransport {
        let server: CollabProjectTestServer
        init(server: CollabProjectTestServer) { self.server = server }
        func send(_ request: URLRequest) async throws -> (status: Int, data: Data) { await server.handleHTTP(request) }
    }

    private final class ServerConnector: CollabSocketConnector {
        let server: CollabProjectTestServer
        let token: String
        init(server: CollabProjectTestServer, token: String) { self.server = server; self.token = token }
        func connect(workspaceID: String, channelID: String, afterSeq: Int64) async throws -> any CollabSocketConnection {
            try await server.openSocket(token: token, target: .legacyChannel(workspaceID: workspaceID, channelID: channelID), afterSeq: afterSeq)
        }
        func connect(target: CollabRoomTarget, afterSeq: Int64) async throws -> any CollabSocketConnection {
            try await server.openSocket(token: token, target: target, afterSeq: afterSeq)
        }
    }
}
