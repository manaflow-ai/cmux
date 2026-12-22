public import Foundation

/// Role granted to a member on an explicitly shared remote workspace (`contract.md` §3).
public nonisolated enum CollabWorkspaceRole: String, Sendable, Hashable, Codable, CaseIterable {
    /// Owner of the remote workspace share; can share, revoke, create channels, and append events.
    case owner
    /// Editor collaborator; can create channels and append messages/collaboration events.
    case editor
    /// Read-only viewer; can list channels, read history, and observe presence, but cannot append.
    case viewer

    /// Whether this role may explicitly share or revoke access for other team members.
    public var canManageShares: Bool { self == .owner }

    /// Whether this role may create channels and append messages or collaboration events.
    public var canAppend: Bool { self == .owner || self == .editor }
}

/// An explicitly shared remote workspace visible to the authenticated user (`GET /v1/collab/workspaces`).
///
/// Local workspaces on this Mac are private by construction and never appear here.
/// Sharing grants access only to this workspace's channels and collaboration events — never terminal
/// access, command execution, input injection, paths, environment values, or secrets.
public nonisolated struct CollabSharedWorkspace: Sendable, Hashable, Identifiable, Codable {
    /// Opaque collaboration workspace identifier (`workspace_id`).
    public var id: String
    /// Remote workspace identifier (`remote_workspace_id`).
    public var remoteWorkspaceID: String
    /// Sanitized display name (`display_name`).
    public var displayName: String
    /// Caller's role on this workspace (`owner`, `editor`, or `viewer`).
    public var role: CollabWorkspaceRole
    /// Monotonic membership epoch incremented on share/revoke changes (`member_epoch`).
    public var memberEpoch: Int
    /// Creation timestamp (`created_at`).
    public var createdAt: Date?
    /// Active share rows known for this workspace (populated when the owner creates/manages shares).
    public var shares: [CollabWorkspaceShare]
    /// True once a live revocation (`revoked` frame / close code `1008` / HTTP `410`/`404`) ended access.
    public var isRevoked: Bool
    /// Optional revocation reason supplied by the server (e.g. `"membership_revoked"`).
    public var revokedReason: String?

    /// Creates a shared remote workspace value.
    public init(
        id: String,
        remoteWorkspaceID: String,
        displayName: String,
        role: CollabWorkspaceRole = .viewer,
        memberEpoch: Int = 1,
        createdAt: Date? = nil,
        shares: [CollabWorkspaceShare] = [],
        isRevoked: Bool = false,
        revokedReason: String? = nil
    ) {
        self.id = id
        self.remoteWorkspaceID = remoteWorkspaceID
        self.displayName = displayName
        self.role = role
        self.memberEpoch = memberEpoch
        self.createdAt = createdAt
        self.shares = shares
        self.isRevoked = isRevoked
        self.revokedReason = revokedReason
    }
}

/// An explicit share membership row returned by `POST /v1/collab/workspaces/{id}/shares`.
public nonisolated struct CollabWorkspaceShare: Sendable, Hashable, Identifiable, Codable {
    /// Stable identifier combining workspace and shared user.
    public var id: String { "\(workspaceID):\(userID)" }
    /// Shared remote workspace identifier.
    public var workspaceID: String
    /// Target user identifier granted access.
    public var userID: String
    /// Granted role (`viewer`, `editor`, `owner`).
    public var role: CollabWorkspaceRole
    /// Membership epoch at the time of the share or revocation.
    public var memberEpoch: Int
    /// When the share was created.
    public var createdAt: Date?
    /// When the share was revoked (`nil` while active).
    public var revokedAt: Date?

    /// Creates a workspace share record.
    public init(
        workspaceID: String,
        userID: String,
        role: CollabWorkspaceRole,
        memberEpoch: Int,
        createdAt: Date? = nil,
        revokedAt: Date? = nil
    ) {
        self.workspaceID = workspaceID
        self.userID = userID
        self.role = role
        self.memberEpoch = memberEpoch
        self.createdAt = createdAt
        self.revokedAt = revokedAt
    }

    /// True while the share has not been revoked.
    public var isActive: Bool { revokedAt == nil }
}
