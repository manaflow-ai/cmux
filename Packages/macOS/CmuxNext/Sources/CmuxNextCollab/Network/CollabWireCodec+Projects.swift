public import Foundation

/// Section 9 primary project-first wire encoders and decoders (`contract.md` §9).
nonisolated extension CollabWireCodec {
    // MARK: - Projects & members

    /// Decodes `GET /v1/collab/projects` (`role` and `member_epoch` strictly required; `chief_context` is `String | null`).
    public func decodeProjectsList(_ data: Data) throws -> [CollabProject] {
        let root = try parseObject(data)
        guard let rawItems = root["projects"] as? [[String: Any]] else {
            throw CollabError.transport("Missing projects array in /v1/collab/projects response.")
        }
        return try rawItems.map(decodeProjectObject(_:))
    }

    /// Decodes `POST /v1/collab/projects`.
    public func decodeProjectResponse(_ data: Data) throws -> CollabProject {
        try decodeProjectObject(try parseObject(data))
    }

    /// Decodes `POST /v1/collab/projects/{project_id}/members` (`role` and `member_epoch` strictly required).
    public func decodeProjectMemberRow(_ data: Data) throws -> CollabProjectMember {
        let obj = try parseObject(data)
        guard let projectID = obj["project_id"] as? String,
              let userID = obj["user_id"] as? String,
              let roleRaw = obj["role"] as? String,
              let role = CollabWorkspaceRole(rawValue: roleRaw),
              let epoch = intValue(obj["member_epoch"]) else {
            throw CollabError.transport("Malformed project member row (project_id, user_id, role, and member_epoch are required).")
        }
        return CollabProjectMember(
            projectID: projectID,
            userID: userID,
            role: role,
            memberEpoch: epoch,
            createdAt: (obj["created_at"] as? String).flatMap(Self.parseDate),
            revokedAt: (obj["revoked_at"] as? String).flatMap(Self.parseDate)
        )
    }

    /// Decodes `DELETE /v1/collab/projects/{project_id}/members/{user_id}`.
    public func decodeProjectMemberRevoke(_ data: Data) throws -> (projectID: String, userID: String, revoked: Bool, memberEpoch: Int) {
        let obj = try parseObject(data)
        guard let projectID = obj["project_id"] as? String,
              let userID = obj["user_id"] as? String,
              let epoch = intValue(obj["member_epoch"]) else {
            throw CollabError.transport("Malformed project member revoke response (project_id, user_id, and member_epoch are required).")
        }
        return (projectID, userID, (obj["revoked"] as? Bool) ?? true, epoch)
    }

    // MARK: - Project channels, links, and threads

    /// Decodes `GET /v1/collab/projects/{project_id}/channels` (`chief_context` is `String | null`).
    public func decodeProjectChannelsList(_ data: Data, projectID: String) throws -> [CollabChannel] {
        let root = try parseObject(data)
        guard let rawItems = root["channels"] as? [[String: Any]] else {
            throw CollabError.transport("Missing channels array in /v1/collab/projects/{id}/channels response.")
        }
        return try rawItems.map { try CollabWireV2Decoder.decodeChannel($0, workspaceID: "", projectID: projectID) }
    }

    /// Decodes `POST /v1/collab/projects/{project_id}/channels`.
    public func decodeProjectChannelResponse(_ data: Data, projectID: String) throws -> CollabChannel {
        try CollabWireV2Decoder.decodeChannel(try parseObject(data), workspaceID: "", projectID: projectID)
    }

    /// Decodes `GET /v1/collab/projects/{project_id}/channels/{channel_id}/workspaces`.
    /// Accepts `{ workspaces: [...] }`, `{ links: [...] }`, or `{ workspace_ids: [...] }` cleanly.
    public func decodeChannelWorkspaceLinks(_ data: Data, projectID: String, channelID: String) throws -> [CollabProjectWorkspaceLink] {
        let root = try parseObject(data)
        if let rawObjects = (root["workspaces"] as? [[String: Any]]) ?? (root["links"] as? [[String: Any]]) {
            return try rawObjects.map { try decodeWorkspaceLinkObject($0, projectID: projectID, channelID: channelID) }
        }
        if let rawIDs = (root["workspace_ids"] as? [String]) ?? (root["workspaces"] as? [String]) {
            return rawIDs.filter { !$0.isEmpty }.map {
                CollabProjectWorkspaceLink(projectID: projectID, channelID: channelID, workspaceID: $0)
            }
        }
        throw CollabError.transport("Missing workspaces/links array in project channel workspace links response.")
    }

    /// Decodes `POST /v1/collab/projects/{project_id}/channels/{channel_id}/workspaces/{workspace_id}`.
    public func decodeChannelWorkspaceLinkResponse(_ data: Data, projectID: String, channelID: String) throws -> CollabProjectWorkspaceLink {
        try decodeWorkspaceLinkObject(try parseObject(data), projectID: projectID, channelID: channelID)
    }

    /// Decodes `GET /v1/collab/projects/{project_id}/channels/{channel_id}/threads`.
    public func decodeProjectThreadsList(_ data: Data, channelID: String) throws -> [CollabThreadSummary] {
        let root = try parseObject(data)
        guard let rawItems = root["threads"] as? [[String: Any]] else {
            throw CollabError.transport("Missing threads array in project channel threads response.")
        }
        return rawItems.compactMap { CollabWireV2Decoder.decodeThread($0, channelID: channelID) }
    }

    /// Decodes `POST /v1/collab/projects/{project_id}/channels/{channel_id}/threads`.
    public func decodeProjectThreadResponse(_ data: Data, channelID: String) throws -> CollabThreadSummary {
        guard let thread = CollabWireV2Decoder.decodeThread(try parseObject(data), channelID: channelID) else {
            throw CollabError.transport("Malformed thread response (thread_id and subject are required).")
        }
        return thread
    }

    // MARK: - Section 9 request encoders

    public func encodeCreateProjectRequest(projectID: String? = nil, name: String, chiefContext: String? = nil) throws -> Data {
        var payload: [String: Any] = ["name": name]
        if let projectID, !projectID.isEmpty { payload["project_id"] = projectID }
        if let chiefContext, !chiefContext.isEmpty { payload["chief_context"] = chiefContext }
        return try serializeJSON(payload)
    }

    public func encodeCreateProjectChannelRequest(channelID: String? = nil, name: String, chiefContext: String? = nil) throws -> Data {
        var payload: [String: Any] = ["name": name]
        if let channelID, !channelID.isEmpty { payload["channel_id"] = channelID }
        if let chiefContext, !chiefContext.isEmpty { payload["chief_context"] = chiefContext }
        return try serializeJSON(payload)
    }

    public func encodeCreateProjectThreadRequest(threadID: String? = nil, subject: String) throws -> Data {
        var payload: [String: Any] = ["subject": subject]
        if let threadID, !threadID.isEmpty { payload["thread_id"] = threadID }
        return try serializeJSON(payload)
    }

    // MARK: - Private object decoders

    private func decodeProjectObject(_ obj: [String: Any]) throws -> CollabProject {
        guard let id = obj["project_id"] as? String, !id.isEmpty,
              let name = obj["name"] as? String else {
            throw CollabError.transport("Project row missing project_id or name.")
        }
        guard let roleRaw = obj["role"] as? String,
              let role = CollabWorkspaceRole(rawValue: roleRaw) else {
            throw CollabError.transport("Project row missing or invalid required 'role' field.")
        }
        guard let epoch = intValue(obj["member_epoch"]) else {
            throw CollabError.transport("Project row missing required 'member_epoch' field.")
        }
        let chiefContext = try CollabWireV2Decoder.decodeOpaqueChiefLabel(obj["chief_context"])
        let createdAt = (obj["created_at"] as? String).flatMap(Self.parseDate)
        return CollabProject(
            id: id,
            name: name,
            chiefContext: chiefContext,
            role: role,
            memberEpoch: epoch,
            createdAt: createdAt
        )
    }

    private func decodeWorkspaceLinkObject(
        _ obj: [String: Any],
        projectID: String,
        channelID: String
    ) throws -> CollabProjectWorkspaceLink {
        guard let workspaceID = obj["workspace_id"] as? String, !workspaceID.isEmpty else {
            throw CollabError.transport("Workspace link row missing workspace_id.")
        }
        let role = (obj["role"] as? String).flatMap(CollabWorkspaceRole.init(rawValue:))
        return CollabProjectWorkspaceLink(
            projectID: (obj["project_id"] as? String) ?? projectID,
            channelID: (obj["channel_id"] as? String) ?? channelID,
            workspaceID: workspaceID,
            remoteWorkspaceID: (obj["remote_workspace_id"] as? String) ?? workspaceID,
            displayName: obj["display_name"] as? String,
            role: role,
            memberEpoch: intValue(obj["member_epoch"]),
            createdAt: ((obj["created_at"] as? String) ?? (obj["linked_at"] as? String)).flatMap(Self.parseDate)
        )
    }
}
