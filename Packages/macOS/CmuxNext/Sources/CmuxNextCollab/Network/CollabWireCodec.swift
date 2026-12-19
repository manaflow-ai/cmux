public import Foundation

/// Server-to-client WebSocket frames (`contract.md` §4, `v: 1`).
public nonisolated enum CollabServerFrame: Sendable, Equatable {
    /// Initial handshake confirming room authorization, `memberEpoch`, and `nextSeq`.
    case hello(workspaceID: String, channelID: String, memberEpoch: Int, nextSeq: Int64)
    /// Ordered durable channel event broadcast by the room.
    case event(CollabChannelEvent)
    /// Server acknowledgement for a client `append` frame.
    case ack(idempotencyKey: String, seq: Int64, eventID: String)
    /// Ephemeral room-local presence broadcast.
    case presence(userID: String, state: CollabPresenceState)
    /// Server error frame (for example `collab.append_via_http`).
    case error(code: String, message: String)
    /// Live membership revocation; server immediately closes with WebSocket code `1008`.
    case revoked(reason: String, memberEpoch: Int)
    /// Forward-compatible unknown frame type ignored per `contract.md` §4.
    case ignored(type: String)
}

/// Paginated response for `GET /v1/collab/workspaces/{id}/channels/{id}/events`.
public nonisolated struct CollabEventsPage: Sendable, Equatable {
    /// Strictly ascending ordered events after the requested cursor.
    public var events: [CollabChannelEvent]
    /// Cursor value to pass as `after=` for the next page or reconnect.
    public var nextAfter: Int64
    /// Whether additional events exist beyond this page.
    public var hasMore: Bool

    /// Creates an events page.
    public init(events: [CollabChannelEvent], nextAfter: Int64, hasMore: Bool) {
        self.events = events
        self.nextAfter = nextAfter
        self.hasMore = hasMore
    }
}

/// JSON encoder and decoder matching the exact `/v1/collab` HTTP and WebSocket v1 wire format (`contract.md`).
public nonisolated struct CollabWireCodec: Sendable {
    /// Creates a wire codec.
    public init() {}

    // MARK: - HTTP responses

    /// Decodes `GET /v1/collab/workspaces`.
    public func decodeWorkspacesList(_ data: Data) throws -> [CollabSharedWorkspace] {
        let root = try parseObject(data)
        guard let rawItems = root["workspaces"] as? [[String: Any]] else {
            throw CollabError.transport("Missing workspaces array in /v1/collab/workspaces response.")
        }
        return try rawItems.map(decodeWorkspace(_:))
    }

    /// Decodes `POST /v1/collab/workspaces/{id}/shares`.
    public func decodeShareRow(_ data: Data) throws -> CollabWorkspaceShare {
        let obj = try parseObject(data)
        guard let workspaceID = obj["workspace_id"] as? String,
              let userID = obj["user_id"] as? String,
              let roleRaw = obj["role"] as? String,
              let role = CollabWorkspaceRole(rawValue: roleRaw),
              let epoch = intValue(obj["member_epoch"]) else {
            throw CollabError.transport("Malformed share row in /v1/collab response (workspace_id, user_id, role, and member_epoch are required).")
        }
        let createdAt = (obj["created_at"] as? String).flatMap(Self.parseDate)
        let revokedAt = (obj["revoked_at"] as? String).flatMap(Self.parseDate)
        return CollabWorkspaceShare(
            workspaceID: workspaceID,
            userID: userID,
            role: role,
            memberEpoch: epoch,
            createdAt: createdAt,
            revokedAt: revokedAt
        )
    }

    /// Decodes `DELETE /v1/collab/workspaces/{id}/shares/{user_id}`.
    public func decodeRevokeResult(_ data: Data) throws -> (workspaceID: String, userID: String, revoked: Bool, memberEpoch: Int) {
        let obj = try parseObject(data)
        guard let workspaceID = obj["workspace_id"] as? String,
              let userID = obj["user_id"] as? String,
              let epoch = intValue(obj["member_epoch"]) else {
            throw CollabError.transport("Malformed revoke response from /v1/collab (workspace_id, user_id, and member_epoch are required).")
        }
        let revoked = (obj["revoked"] as? Bool) ?? true
        return (workspaceID, userID, revoked, epoch)
    }

    /// Decodes `GET /v1/collab/workspaces/{id}/channels`.
    public func decodeChannelsList(_ data: Data, workspaceID: String) throws -> [CollabChannel] {
        let root = try parseObject(data)
        guard let rawItems = root["channels"] as? [[String: Any]] else {
            throw CollabError.transport("Missing channels array in /v1/collab channels response.")
        }
        return try rawItems.map { try decodeChannel($0, workspaceID: workspaceID) }
    }

    /// Decodes `POST /v1/collab/workspaces/{id}/channels`.
    public func decodeChannelResponse(_ data: Data, workspaceID: String) throws -> CollabChannel {
        try decodeChannel(try parseObject(data), workspaceID: workspaceID)
    }

    /// Decodes `GET /v1/collab/workspaces/{id}/channels/{id}/events`.
    public func decodeEventsPage(_ data: Data) throws -> CollabEventsPage {
        let root = try parseObject(data)
        guard let rawItems = root["events"] as? [[String: Any]] else {
            throw CollabError.transport("Missing events array in /v1/collab events response.")
        }
        let events = try rawItems.map(decodeEventObject(_:))
        let nextAfter = int64Value(root["next_after"]) ?? (events.last?.seq ?? 0)
        let hasMore = (root["has_more"] as? Bool) ?? false
        return CollabEventsPage(events: events, nextAfter: nextAfter, hasMore: hasMore)
    }

    /// Decodes `POST /v1/collab/workspaces/{id}/channels/{id}/events`.
    public func decodeEventResponse(_ data: Data) throws -> CollabChannelEvent {
        try decodeEventObject(try parseObject(data))
    }

    /// Decodes `{ "code": string, "message": string }` error payloads (`contract.md` §2).
    public func decodeServerError(status: Int, data: Data) -> CollabError {
        if let obj = try? parseObject(data) {
            let rawCode = obj["code"] as? String
            let parsedCode = rawCode.flatMap(CollabErrorCode.init(rawValue:))
            let message = (obj["message"] as? String) ?? rawCode ?? "HTTP \(status)"
            if parsedCode == .localPrivate { return .localWorkspacePrivate }
            if status == 401 || parsedCode == .unauthenticated {
                return .server(status: status, code: .unauthenticated, rawCode: rawCode, message: message)
            }
            return .server(status: status, code: parsedCode, rawCode: rawCode, message: message)
        }
        let fallback = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = fallback.flatMap { $0.isEmpty ? nil : $0 } ?? "HTTP \(status)"
        return .server(status: status, code: nil, rawCode: nil, message: message)
    }

    // MARK: - HTTP request encoders

    /// Encodes `POST /v1/collab/workspaces/{id}/shares`.
    public func encodeShareRequest(userID: String, role: CollabWorkspaceRole, idempotencyKey: String) throws -> Data {
        let payload: [String: Any] = [
            "user_id": userID,
            "role": role.rawValue,
            "idempotency_key": idempotencyKey,
        ]
        return try serializeJSON(payload)
    }

    /// Encodes `POST /v1/collab/workspaces/{id}/channels`.
    public func encodeCreateChannelRequest(name: String) throws -> Data {
        try serializeJSON(["name": name])
    }

    /// Encodes `POST /v1/collab/workspaces/{id}/channels/{id}/events` with optional additive v2 `thread_id`.
    public func encodeAppendEventRequest(idempotencyKey: String, body: CollabChannelEvent.Body, threadID: String? = nil) throws -> Data {
        let (kind, bodyDict) = encodeEventBody(body)
        var payload: [String: Any] = [
            "idempotency_key": idempotencyKey,
            "kind": kind.rawValue,
            "body": bodyDict,
        ]
        if let threadID, !threadID.isEmpty { payload["thread_id"] = threadID }
        return try serializeJSON(payload)
    }

    // MARK: - WebSocket v1 frames

    /// Encodes a client `append` frame (`v: 1, t: "append"`).
    public func encodeWebSocketAppendFrame(idempotencyKey: String, body: CollabChannelEvent.Body) throws -> String {
        let (kind, bodyDict) = encodeEventBody(body)
        let frame: [String: Any] = [
            "v": 1,
            "t": "append",
            "idempotency_key": idempotencyKey,
            "kind": kind.rawValue,
            "body": bodyDict,
        ]
        let data = try serializeJSON(frame)
        guard data.count <= CollabPrivacyGuard.maxWebSocketFrameBytes else {
            throw CollabError.rejectedPayload("WebSocket frame exceeds the 64 KiB limit.")
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Encodes a client `presence` frame (`v: 1, t: "presence"`).
    public func encodeWebSocketPresenceFrame(state: CollabPresenceState) throws -> String {
        let frame: [String: Any] = [
            "v": 1,
            "t": "presence",
            "state": state.rawValue,
        ]
        let data = try serializeJSON(frame)
        return String(decoding: data, as: UTF8.self)
    }

    /// Decodes a UTF-8 JSON WebSocket server frame (`contract.md` §4).
    public func decodeServerFrame(_ text: String) throws -> CollabServerFrame {
        let obj = try parseObject(Data(text.utf8))
        guard let type = obj["t"] as? String else {
            throw CollabError.transport("WebSocket frame missing 't' field.")
        }
        switch type {
        case "hello":
            guard let workspaceID = obj["workspace_id"] as? String,
                  let channelID = obj["channel_id"] as? String else {
                throw CollabError.transport("Malformed 'hello' WebSocket frame.")
            }
            let epoch = intValue(obj["member_epoch"]) ?? 1
            let nextSeq = int64Value(obj["next_seq"]) ?? 1
            return .hello(workspaceID: workspaceID, channelID: channelID, memberEpoch: epoch, nextSeq: nextSeq)
        case "event":
            return .event(try decodeEventObject(obj))
        case "ack":
            guard let key = obj["idempotency_key"] as? String,
                  let eventID = obj["event_id"] as? String,
                  let seq = int64Value(obj["seq"]) else {
                throw CollabError.transport("Malformed 'ack' WebSocket frame.")
            }
            return .ack(idempotencyKey: key, seq: seq, eventID: eventID)
        case "presence":
            guard let userID = obj["user_id"] as? String,
                  let stateRaw = obj["state"] as? String,
                  let state = CollabPresenceState(rawValue: stateRaw) else {
                throw CollabError.transport("Malformed 'presence' WebSocket frame.")
            }
            return .presence(userID: userID, state: state)
        case "error":
            let code = (obj["code"] as? String) ?? "collab.error"
            let message = (obj["message"] as? String) ?? code
            return .error(code: code, message: message)
        case "revoked":
            let reason = (obj["reason"] as? String) ?? "membership_revoked"
            let epoch = intValue(obj["member_epoch"]) ?? 0
            return .revoked(reason: reason, memberEpoch: epoch)
        default:
            return .ignored(type: type)
        }
    }

    // MARK: - Private helpers

    private func decodeWorkspace(_ obj: [String: Any]) throws -> CollabSharedWorkspace {
        guard let id = obj["workspace_id"] as? String else {
            throw CollabError.transport("Workspace row missing workspace_id.")
        }
        guard let roleRaw = obj["role"] as? String,
              let role = CollabWorkspaceRole(rawValue: roleRaw) else {
            throw CollabError.transport("Workspace row missing or invalid required 'role' field.")
        }
        guard let epoch = intValue(obj["member_epoch"]) else {
            throw CollabError.transport("Workspace row missing required 'member_epoch' field.")
        }
        let remoteID = (obj["remote_workspace_id"] as? String) ?? id
        let displayName = (obj["display_name"] as? String) ?? id
        let createdAt = (obj["created_at"] as? String).flatMap(Self.parseDate)
        return CollabSharedWorkspace(
            id: id,
            remoteWorkspaceID: remoteID,
            displayName: displayName,
            role: role,
            memberEpoch: epoch,
            createdAt: createdAt
        )
    }

    private func decodeChannel(_ obj: [String: Any], workspaceID: String) throws -> CollabChannel {
        try CollabWireV2Decoder.decodeChannel(obj, workspaceID: workspaceID)
    }

    private func decodeEventObject(_ obj: [String: Any]) throws -> CollabChannelEvent {
        guard let seq = int64Value(obj["seq"]),
              let eventID = obj["event_id"] as? String,
              let kindRaw = obj["kind"] as? String,
              let kind = CollabChannelEvent.Kind(rawValue: kindRaw),
              let actorID = obj["actor_id"] as? String,
              let bodyObj = obj["body"] as? [String: Any] else {
            throw CollabError.transport("Malformed event object in /v1/collab payload.")
        }
        let idempotencyKey = (obj["idempotency_key"] as? String) ?? eventID
        let createdAt = (obj["created_at"] as? String).flatMap(Self.parseDate) ?? Date()
        let projectID = (obj["project_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let channelID = (obj["channel_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let threadID = (obj["thread_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let workspaceID = (obj["workspace_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let isChiefActor = (obj["actor_kind"] as? String)?.lowercased() == "chief"
        let body: CollabChannelEvent.Body
        switch kind {
        case .message:
            let text = (bodyObj["text"] as? String) ?? ""
            body = .message(text: text)
        case .collaboration:
            let resourceID = (bodyObj["resource_id"] as? String) ?? "workspace"
            let operation = (bodyObj["operation"] as? String) ?? "update"
            var selection: CollabCollaborationBody.Selection?
            if let sel = bodyObj["selection"] as? [String: Any],
               let start = intValue(sel["start"]),
               let end = intValue(sel["end"]) {
                selection = CollabCollaborationBody.Selection(start: start, end: end)
            }
            body = .collaboration(CollabCollaborationBody(resourceID: resourceID, operation: operation, selection: selection))
        case .presence:
            let state = (bodyObj["state"] as? String).flatMap(CollabPresenceState.init(rawValue:)) ?? .online
            body = .presence(state: state)
        }
        return CollabChannelEvent(
            id: eventID,
            seq: seq,
            idempotencyKey: idempotencyKey,
            kind: kind,
            actorID: actorID,
            projectID: projectID,
            channelID: channelID,
            threadID: threadID,
            workspaceID: workspaceID,
            isChiefActor: isChiefActor,
            body: body,
            createdAt: createdAt,
            deliveryState: .sent
        )
    }

    private func encodeEventBody(_ body: CollabChannelEvent.Body) -> (CollabChannelEvent.Kind, [String: Any]) {
        switch body {
        case let .message(text):
            return (.message, ["text": text])
        case let .collaboration(update):
            var dict: [String: Any] = [
                "resource_id": update.resourceID,
                "operation": update.operation,
            ]
            if let sel = update.selection {
                dict["selection"] = ["start": sel.start, "end": sel.end]
            }
            return (.collaboration, dict)
        case let .presence(state):
            return (.presence, ["state": state.rawValue])
        }
    }

    internal func parseObject(_ data: Data) throws -> [String: Any] {
        let json = try JSONSerialization.jsonObject(with: data, options: [])
        guard let object = json as? [String: Any] else {
            throw CollabError.transport("Expected JSON object in /v1/collab payload.")
        }
        return object
    }

    internal func serializeJSON(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    internal func intValue(_ raw: Any?) -> Int? {
        if let n = raw as? Int { return n }
        if let n = raw as? NSNumber { return n.intValue }
        return nil
    }

    internal func int64Value(_ raw: Any?) -> Int64? {
        if let n = raw as? Int64 { return n }
        if let n = raw as? Int { return Int64(n) }
        if let n = raw as? NSNumber { return n.int64Value }
        return nil
    }

    /// Parses RFC3339 timestamps with or without fractional seconds using Foundation's cached ISO8601 format style.
    static func parseDate(_ raw: String) -> Date? {
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw) {
            return date
        }
        return try? Date.ISO8601FormatStyle().parse(raw)
    }
}
