public import Foundation

/// Actor owning all `/v1/collab` HTTP operations (`contract.md` §3).
///
/// Never sends any request while `isEnabled` is false; enforces `CollabPrivacyGuard` on every outbound payload.
public actor CollabHTTPClient {
    private let baseURLProvider: @Sendable () async -> URL?
    private let authProvider: @Sendable () async -> CollabAuthContext?
    private let enabledProvider: @Sendable () async -> Bool
    private let transport: any CollabHTTPTransport
    internal let codec: CollabWireCodec
    internal let guardPolicy: CollabPrivacyGuard

    /// Creates an HTTP client for `/v1/collab`.
    public init(
        baseURL: @escaping @Sendable () async -> URL?,
        auth: @escaping @Sendable () async -> CollabAuthContext?,
        isEnabled: @escaping @Sendable () async -> Bool,
        transport: (any CollabHTTPTransport)? = nil,
        codec: CollabWireCodec = CollabWireCodec(),
        guardPolicy: CollabPrivacyGuard = CollabPrivacyGuard()
    ) {
        baseURLProvider = baseURL
        authProvider = auth
        enabledProvider = isEnabled
        self.transport = transport ?? URLSessionCollabHTTPTransport()
        self.codec = codec
        self.guardPolicy = guardPolicy
    }

    /// `GET /v1/collab/workspaces` — lists explicitly shared remote workspaces visible to the caller.
    public func listWorkspaces() async throws -> [CollabSharedWorkspace] {
        let (status, data) = try await perform(method: "GET", path: "/v1/collab/workspaces")
        guard status == 200 else { throw codec.decodeServerError(status: status, data: data) }
        return try codec.decodeWorkspacesList(data)
    }

    /// `POST /v1/collab/workspaces/{workspace_id}/shares` — explicitly shares a remote workspace with `userID`.
    public func shareWorkspace(
        workspaceID: String,
        localWorkspaceIDs: Set<String> = [],
        userID: String,
        role: CollabWorkspaceRole,
        idempotencyKey: String
    ) async throws -> CollabWorkspaceShare {
        try guardPolicy.validateRemoteWorkspaceID(workspaceID, localWorkspaceIDs: localWorkspaceIDs)
        guard role == .editor || role == .viewer else {
            throw CollabError.rejectedPayload("New shares must grant 'editor' or 'viewer' role.")
        }
        let body = try codec.encodeShareRequest(userID: userID, role: role, idempotencyKey: idempotencyKey)
        let encodedID = Self.encodeSegment(workspaceID)
        let (status, data) = try await perform(
            method: "POST",
            path: "/v1/collab/workspaces/\(encodedID)/shares",
            body: body
        )
        guard status == 200 || status == 201 else { throw codec.decodeServerError(status: status, data: data) }
        return try codec.decodeShareRow(data)
    }

    /// `DELETE /v1/collab/workspaces/{workspace_id}/shares/{user_id}` — revokes a user's access.
    public func revokeShare(
        workspaceID: String,
        userID: String
    ) async throws -> (workspaceID: String, userID: String, revoked: Bool, memberEpoch: Int) {
        let encodedWorkspace = Self.encodeSegment(workspaceID)
        let encodedUser = Self.encodeSegment(userID)
        let (status, data) = try await perform(
            method: "DELETE",
            path: "/v1/collab/workspaces/\(encodedWorkspace)/shares/\(encodedUser)"
        )
        guard status == 200 else { throw codec.decodeServerError(status: status, data: data) }
        return try codec.decodeRevokeResult(data)
    }

    /// `GET /v1/collab/workspaces/{workspace_id}/channels` — lists active channels in a shared workspace.
    public func listChannels(workspaceID: String) async throws -> [CollabChannel] {
        let encodedWorkspace = Self.encodeSegment(workspaceID)
        let (status, data) = try await perform(method: "GET", path: "/v1/collab/workspaces/\(encodedWorkspace)/channels")
        guard status == 200 else { throw codec.decodeServerError(status: status, data: data) }
        return try codec.decodeChannelsList(data, workspaceID: workspaceID)
    }

    /// `POST /v1/collab/workspaces/{workspace_id}/channels` — creates a new channel (editor or owner).
    public func createChannel(workspaceID: String, name: String) async throws -> CollabChannel {
        let validName = try guardPolicy.validateChannelName(name)
        let body = try codec.encodeCreateChannelRequest(name: validName)
        let encodedWorkspace = Self.encodeSegment(workspaceID)
        let (status, data) = try await perform(
            method: "POST",
            path: "/v1/collab/workspaces/\(encodedWorkspace)/channels",
            body: body
        )
        guard status == 200 || status == 201 else { throw codec.decodeServerError(status: status, data: data) }
        return try codec.decodeChannelResponse(data, workspaceID: workspaceID)
    }

    /// `GET /v1/collab/workspaces/{workspace_id}/channels/{channel_id}/events?after=N&limit=M`.
    public func backfillEvents(
        workspaceID: String,
        channelID: String,
        after: Int64 = 0,
        limit: Int = 100
    ) async throws -> CollabEventsPage {
        let clampedLimit = max(1, min(1000, limit))
        let encodedWorkspace = Self.encodeSegment(workspaceID)
        let encodedChannel = Self.encodeSegment(channelID)
        let query = [
            URLQueryItem(name: "after", value: String(max(0, after))),
            URLQueryItem(name: "limit", value: String(clampedLimit)),
        ]
        let (status, data) = try await perform(
            method: "GET",
            path: "/v1/collab/workspaces/\(encodedWorkspace)/channels/\(encodedChannel)/events",
            queryItems: query
        )
        guard status == 200 else { throw codec.decodeServerError(status: status, data: data) }
        return try codec.decodeEventsPage(data)
    }

    /// `POST /v1/collab/workspaces/{workspace_id}/channels/{channel_id}/events` — appends a validated event.
    public func appendEvent(
        workspaceID: String,
        channelID: String,
        idempotencyKey: String,
        body: CollabChannelEvent.Body,
        threadID: String? = nil
    ) async throws -> CollabChannelEvent {
        if case .presence = body {
            throw CollabError.rejectedPayload("Presence is an ephemeral WebSocket frame and cannot be sent to POST /events.")
        }
        try guardPolicy.validateEventBody(body)
        let dataBody = try codec.encodeAppendEventRequest(idempotencyKey: idempotencyKey, body: body, threadID: threadID)
        let encodedWorkspace = Self.encodeSegment(workspaceID)
        let encodedChannel = Self.encodeSegment(channelID)
        let (status, data) = try await perform(
            method: "POST",
            path: "/v1/collab/workspaces/\(encodedWorkspace)/channels/\(encodedChannel)/events",
            body: dataBody
        )
        guard status == 200 || status == 201 else { throw codec.decodeServerError(status: status, data: data) }
        return try codec.decodeEventResponse(data)
    }

    /// Builds an authenticated WebSocket upgrade `URLRequest` for a legacy v1 workspace channel room (`contract.md` §4).
    public func webSocketUpgradeRequest(workspaceID: String, channelID: String, after: Int64?) async throws -> URLRequest {
        let encodedWorkspace = Self.encodeSegment(workspaceID)
        let encodedChannel = Self.encodeSegment(channelID)
        let query = (after.flatMap { $0 > 0 ? [URLQueryItem(name: "after", value: String($0))] : nil }) ?? []
        return try await buildWebSocketRequest(
            path: "/v1/collab/workspaces/\(encodedWorkspace)/channels/\(encodedChannel)/ws",
            queryItems: query
        )
    }

    internal func buildWebSocketRequest(path: String, queryItems: [URLQueryItem]) async throws -> URLRequest {
        guard await enabledProvider() else { throw CollabError.featureDisabled }
        guard let baseURL = await baseURLProvider() else {
            throw CollabError.unconfigured("No /v1/collab endpoint is configured.")
        }
        guard let auth = await authProvider(), !auth.bearerToken.isEmpty else {
            throw CollabError.unauthenticated
        }
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true) else {
            throw CollabError.unconfigured("Invalid collaboration endpoint URL.")
        }
        switch components.scheme?.lowercased() {
        case "https": components.scheme = "wss"
        case "http": components.scheme = "ws"
        case "ws", "wss": break
        default: throw CollabError.unconfigured("Unsupported URL scheme for collaboration WebSocket.")
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = basePath + path
        if !queryItems.isEmpty { components.queryItems = queryItems }
        guard let url = components.url else {
            throw CollabError.unconfigured("Could not construct collaboration WebSocket URL.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(auth.bearerToken)", forHTTPHeaderField: "Authorization")
        if let teamID = auth.teamID, !teamID.isEmpty {
            request.setValue(teamID, forHTTPHeaderField: "x-cmux-team")
        }
        return request
    }

    internal func perform(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: Data? = nil
    ) async throws -> (status: Int, data: Data) {
        guard await enabledProvider() else { throw CollabError.featureDisabled }
        guard let baseURL = await baseURLProvider() else {
            throw CollabError.unconfigured("No /v1/collab endpoint is configured.")
        }
        guard let auth = await authProvider(), !auth.bearerToken.isEmpty else {
            throw CollabError.unauthenticated
        }
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true) else {
            throw CollabError.unconfigured("Invalid collaboration endpoint URL.")
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = basePath + path
        if !queryItems.isEmpty { components.queryItems = queryItems }
        guard let url = components.url else {
            throw CollabError.unconfigured("Could not construct request URL for \(path).")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(auth.bearerToken)", forHTTPHeaderField: "Authorization")
        if let teamID = auth.teamID, !teamID.isEmpty {
            request.setValue(teamID, forHTTPHeaderField: "x-cmux-team")
        }
        if let body {
            request.httpBody = body
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }
        do {
            return try await transport.send(request)
        } catch let error as CollabError {
            throw error
        } catch {
            throw CollabError.transport(error.localizedDescription)
        }
    }

    internal static func encodeSegment(_ raw: String) -> String {
        raw.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?&#%"))) ?? raw
    }
}
