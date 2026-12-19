public import Foundation

/// Section 9 primary project-first HTTP & WebSocket endpoints (`contract.md` §9).
///
/// Legacy workspace-first endpoints remain in `CollabHTTPClient.swift` for backward compatibility.
extension CollabHTTPClient {
    // MARK: - Projects & members

    /// `GET /v1/collab/projects` — lists active projects with an active member row for the caller.
    public func listProjects() async throws -> [CollabProject] {
        let (status, data) = try await perform(method: "GET", path: "/v1/collab/projects")
        guard status == 200 else { throw codec.decodeServerError(status: status, data: data) }
        return try codec.decodeProjectsList(data)
    }

    /// `POST /v1/collab/projects` — creates an isolated project and its owner member row.
    public func createProject(
        projectID: String? = nil,
        name: String,
        chiefContext: String? = nil
    ) async throws -> CollabProject {
        let validName = try guardPolicy.validateChannelName(name)
        if let chiefContext, !chiefContext.isEmpty {
            try guardPolicy.validateOpaqueMetadataLabel(chiefContext)
        }
        let body = try codec.encodeCreateProjectRequest(projectID: projectID, name: validName, chiefContext: chiefContext)
        let (status, data) = try await perform(method: "POST", path: "/v1/collab/projects", body: body)
        guard status == 200 || status == 201 else { throw codec.decodeServerError(status: status, data: data) }
        return try codec.decodeProjectResponse(data)
    }

    /// `POST /v1/collab/projects/{project_id}/members` — explicitly grants viewer or editor membership.
    public func shareProjectMember(
        projectID: String,
        userID: String,
        role: CollabWorkspaceRole,
        idempotencyKey: String
    ) async throws -> CollabProjectMember {
        guard role == .editor || role == .viewer else {
            throw CollabError.rejectedPayload("New project shares must grant 'editor' or 'viewer' role.")
        }
        let body = try codec.encodeShareRequest(userID: userID, role: role, idempotencyKey: idempotencyKey)
        let p = Self.encodeSegment(projectID)
        let (status, data) = try await perform(method: "POST", path: "/v1/collab/projects/\(p)/members", body: body)
        guard status == 200 || status == 201 else { throw codec.decodeServerError(status: status, data: data) }
        return try codec.decodeProjectMemberRow(data)
    }

    /// `DELETE /v1/collab/projects/{project_id}/members/{user_id}` — increments epoch and revokes project sockets.
    public func revokeProjectMember(
        projectID: String,
        userID: String
    ) async throws -> (projectID: String, userID: String, revoked: Bool, memberEpoch: Int) {
        let p = Self.encodeSegment(projectID)
        let u = Self.encodeSegment(userID)
        let (status, data) = try await perform(method: "DELETE", path: "/v1/collab/projects/\(p)/members/\(u)")
        guard status == 200 else { throw codec.decodeServerError(status: status, data: data) }
        return try codec.decodeProjectMemberRevoke(data)
    }

    // MARK: - Project channels & independently authorized workspace links

    /// `GET /v1/collab/projects/{project_id}/channels` — lists channels inside a project (`chief_context` is `String | null`).
    public func listProjectChannels(projectID: String) async throws -> [CollabChannel] {
        let p = Self.encodeSegment(projectID)
        let (status, data) = try await perform(method: "GET", path: "/v1/collab/projects/\(p)/channels")
        guard status == 200 else { throw codec.decodeServerError(status: status, data: data) }
        return try codec.decodeProjectChannelsList(data, projectID: projectID)
    }

    /// `POST /v1/collab/projects/{project_id}/channels` — creates a project channel with optional opaque `chief_context`.
    public func createProjectChannel(
        projectID: String,
        channelID: String? = nil,
        name: String,
        chiefContext: String? = nil
    ) async throws -> CollabChannel {
        let validName = try guardPolicy.validateChannelName(name)
        if let chiefContext, !chiefContext.isEmpty {
            try guardPolicy.validateOpaqueMetadataLabel(chiefContext)
        }
        let body = try codec.encodeCreateProjectChannelRequest(channelID: channelID, name: validName, chiefContext: chiefContext)
        let p = Self.encodeSegment(projectID)
        let (status, data) = try await perform(method: "POST", path: "/v1/collab/projects/\(p)/channels", body: body)
        guard status == 200 || status == 201 else { throw codec.decodeServerError(status: status, data: data) }
        return try codec.decodeProjectChannelResponse(data, projectID: projectID)
    }

    /// `GET /v1/collab/projects/{project_id}/channels/{channel_id}/workspaces` — returns ONLY links active for caller.
    public func listChannelWorkspaces(projectID: String, channelID: String) async throws -> [CollabProjectWorkspaceLink] {
        let p = Self.encodeSegment(projectID)
        let c = Self.encodeSegment(channelID)
        let (status, data) = try await perform(method: "GET", path: "/v1/collab/projects/\(p)/channels/\(c)/workspaces")
        guard status == 200 else { throw codec.decodeServerError(status: status, data: data) }
        return try codec.decodeChannelWorkspaceLinks(data, projectID: projectID, channelID: channelID)
    }

    /// `POST /v1/collab/projects/{project_id}/channels/{channel_id}/workspaces/{workspace_id}` — links an eligible remote workspace.
    /// Rejects local workspaces client-side before any HTTP call.
    public func linkChannelWorkspace(
        projectID: String,
        channelID: String,
        workspaceID: String,
        localWorkspaceIDs: Set<String> = []
    ) async throws -> CollabProjectWorkspaceLink {
        try guardPolicy.validateRemoteWorkspaceID(workspaceID, localWorkspaceIDs: localWorkspaceIDs)
        let p = Self.encodeSegment(projectID)
        let c = Self.encodeSegment(channelID)
        let w = Self.encodeSegment(workspaceID)
        let (status, data) = try await perform(method: "POST", path: "/v1/collab/projects/\(p)/channels/\(c)/workspaces/\(w)")
        guard status == 200 || status == 201 else { throw codec.decodeServerError(status: status, data: data) }
        return try codec.decodeChannelWorkspaceLinkResponse(data, projectID: projectID, channelID: channelID)
    }

    /// `DELETE /v1/collab/projects/{project_id}/channels/{channel_id}/workspaces/{workspace_id}` — revokes link only.
    public func unlinkChannelWorkspace(projectID: String, channelID: String, workspaceID: String) async throws {
        let p = Self.encodeSegment(projectID)
        let c = Self.encodeSegment(channelID)
        let w = Self.encodeSegment(workspaceID)
        let (status, data) = try await perform(method: "DELETE", path: "/v1/collab/projects/\(p)/channels/\(c)/workspaces/\(w)")
        guard status == 200 || status == 204 else { throw codec.decodeServerError(status: status, data: data) }
    }

    // MARK: - Threads, per-workspace events, and project WebSocket rooms

    /// `GET /v1/collab/projects/{project_id}/channels/{channel_id}/threads`.
    public func listProjectThreads(projectID: String, channelID: String) async throws -> [CollabThreadSummary] {
        let p = Self.encodeSegment(projectID)
        let c = Self.encodeSegment(channelID)
        let (status, data) = try await perform(method: "GET", path: "/v1/collab/projects/\(p)/channels/\(c)/threads")
        guard status == 200 else { throw codec.decodeServerError(status: status, data: data) }
        return try codec.decodeProjectThreadsList(data, channelID: channelID)
    }

    /// `POST /v1/collab/projects/{project_id}/channels/{channel_id}/threads`.
    public func createProjectThread(
        projectID: String,
        channelID: String,
        threadID: String? = nil,
        subject: String
    ) async throws -> CollabThreadSummary {
        let validSubject = try guardPolicy.validateChannelName(subject)
        let body = try codec.encodeCreateProjectThreadRequest(threadID: threadID, subject: validSubject)
        let p = Self.encodeSegment(projectID)
        let c = Self.encodeSegment(channelID)
        let (status, data) = try await perform(method: "POST", path: "/v1/collab/projects/\(p)/channels/\(c)/threads", body: body)
        guard status == 200 || status == 201 else { throw codec.decodeServerError(status: status, data: data) }
        return try codec.decodeProjectThreadResponse(data, channelID: channelID)
    }

    /// `GET /v1/collab/projects/{project_id}/channels/{channel_id}/threads/{thread_id}/events?workspace_id=...&after=...&limit=...`.
    public func backfillProjectThreadEvents(
        projectID: String,
        channelID: String,
        threadID: String,
        workspaceID: String,
        localWorkspaceIDs: Set<String> = [],
        after: Int64 = 0,
        limit: Int = 100
    ) async throws -> CollabEventsPage {
        try guardPolicy.validateRemoteWorkspaceID(workspaceID, localWorkspaceIDs: localWorkspaceIDs)
        let clampedLimit = max(1, min(1000, limit))
        let p = Self.encodeSegment(projectID)
        let c = Self.encodeSegment(channelID)
        let t = Self.encodeSegment(threadID)
        let query = [
            URLQueryItem(name: "workspace_id", value: workspaceID),
            URLQueryItem(name: "after", value: String(max(0, after))),
            URLQueryItem(name: "limit", value: String(clampedLimit)),
        ]
        let (status, data) = try await perform(
            method: "GET",
            path: "/v1/collab/projects/\(p)/channels/\(c)/threads/\(t)/events",
            queryItems: query
        )
        guard status == 200 else { throw codec.decodeServerError(status: status, data: data) }
        return try codec.decodeEventsPage(data)
    }

    /// `POST /v1/collab/projects/{project_id}/channels/{channel_id}/threads/{thread_id}/events?workspace_id=...`.
    public func appendProjectThreadEvent(
        projectID: String,
        channelID: String,
        threadID: String,
        workspaceID: String,
        localWorkspaceIDs: Set<String> = [],
        idempotencyKey: String,
        body: CollabChannelEvent.Body
    ) async throws -> CollabChannelEvent {
        try guardPolicy.validateRemoteWorkspaceID(workspaceID, localWorkspaceIDs: localWorkspaceIDs)
        if case .presence = body {
            throw CollabError.rejectedPayload("Presence is an ephemeral WebSocket frame and cannot be sent to POST /events.")
        }
        try guardPolicy.validateEventBody(body)
        let dataBody = try codec.encodeAppendEventRequest(idempotencyKey: idempotencyKey, body: body)
        let p = Self.encodeSegment(projectID)
        let c = Self.encodeSegment(channelID)
        let t = Self.encodeSegment(threadID)
        let (status, data) = try await perform(
            method: "POST",
            path: "/v1/collab/projects/\(p)/channels/\(c)/threads/\(t)/events",
            queryItems: [URLQueryItem(name: "workspace_id", value: workspaceID)],
            body: dataBody
        )
        guard status == 200 || status == 201 else { throw codec.decodeServerError(status: status, data: data) }
        return try codec.decodeEventResponse(data)
    }

    /// `GET /v1/collab/projects/{project_id}/channels/{channel_id}/threads/{thread_id}/ws?workspace_id=...&after=...`.
    public func projectThreadWebSocketUpgradeRequest(
        projectID: String,
        channelID: String,
        threadID: String,
        workspaceID: String,
        localWorkspaceIDs: Set<String> = [],
        after: Int64?
    ) async throws -> URLRequest {
        try guardPolicy.validateRemoteWorkspaceID(workspaceID, localWorkspaceIDs: localWorkspaceIDs)
        let p = Self.encodeSegment(projectID)
        let c = Self.encodeSegment(channelID)
        let t = Self.encodeSegment(threadID)
        var query = [URLQueryItem(name: "workspace_id", value: workspaceID)]
        if let after, after > 0 {
            query.append(URLQueryItem(name: "after", value: String(after)))
        }
        return try await buildWebSocketRequest(
            path: "/v1/collab/projects/\(p)/channels/\(c)/threads/\(t)/ws",
            queryItems: query
        )
    }
}
