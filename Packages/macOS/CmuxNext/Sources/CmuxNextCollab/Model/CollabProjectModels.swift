public import Foundation

/// An isolated collaboration project returned by `GET/POST /v1/collab/projects` (`contract.md` §9).
public nonisolated struct CollabProject: Sendable, Hashable, Identifiable, Codable {
    /// Server-assigned or caller-provided opaque project identifier (`project_id`).
    public var id: String
    /// Human-readable project name.
    public var name: String
    /// Opaque Chief context label (`String | null` in Section 9; never contains paths, commands, or secrets).
    public var chiefContext: String?
    /// Required authenticated caller membership role (`owner`, `editor`, `viewer`).
    public var role: CollabWorkspaceRole
    /// Required monotonically increasing membership epoch incremented on revocations.
    public var memberEpoch: Int
    /// Project creation timestamp.
    public var createdAt: Date?
    /// True once live revocation invalidated membership in this project.
    public var isRevoked: Bool
    /// Reason reported by live revocation, if any.
    public var revokedReason: String?

    public init(
        id: String,
        name: String,
        chiefContext: String? = nil,
        role: CollabWorkspaceRole,
        memberEpoch: Int,
        createdAt: Date? = nil,
        isRevoked: Bool = false,
        revokedReason: String? = nil
    ) {
        self.id = id
        self.name = name
        self.chiefContext = chiefContext
        self.role = role
        self.memberEpoch = memberEpoch
        self.createdAt = createdAt
        self.isRevoked = isRevoked
        self.revokedReason = revokedReason
    }
}

/// An explicit project membership row returned by `POST /v1/collab/projects/{project_id}/members` (`contract.md` §9).
public nonisolated struct CollabProjectMember: Sendable, Hashable, Identifiable, Codable {
    public var id: String { "\(projectID):\(userID)" }
    public var projectID: String
    public var userID: String
    public var role: CollabWorkspaceRole
    public var memberEpoch: Int
    public var createdAt: Date?
    public var revokedAt: Date?

    public init(
        projectID: String,
        userID: String,
        role: CollabWorkspaceRole,
        memberEpoch: Int,
        createdAt: Date? = nil,
        revokedAt: Date? = nil
    ) {
        self.projectID = projectID
        self.userID = userID
        self.role = role
        self.memberEpoch = memberEpoch
        self.createdAt = createdAt
        self.revokedAt = revokedAt
    }

    public var isActive: Bool { revokedAt == nil }
}

/// An independently authorized link between a project channel and an explicitly shared remote workspace (`contract.md` §9).
///
/// A link is metadata only: access to events or sockets for `workspaceID` still requires an independent active remote
/// workspace share for the caller.
public nonisolated struct CollabProjectWorkspaceLink: Sendable, Hashable, Identifiable, Codable {
    public var id: String { "\(projectID):\(channelID):\(workspaceID)" }
    public var projectID: String
    public var channelID: String
    public var workspaceID: String
    public var remoteWorkspaceID: String
    public var displayName: String?
    public var role: CollabWorkspaceRole?
    public var memberEpoch: Int?
    public var createdAt: Date?

    public init(
        projectID: String,
        channelID: String,
        workspaceID: String,
        remoteWorkspaceID: String? = nil,
        displayName: String? = nil,
        role: CollabWorkspaceRole? = nil,
        memberEpoch: Int? = nil,
        createdAt: Date? = nil
    ) {
        self.projectID = projectID
        self.channelID = channelID
        self.workspaceID = workspaceID
        self.remoteWorkspaceID = remoteWorkspaceID ?? workspaceID
        self.displayName = displayName
        self.role = role
        self.memberEpoch = memberEpoch
        self.createdAt = createdAt
    }
}
