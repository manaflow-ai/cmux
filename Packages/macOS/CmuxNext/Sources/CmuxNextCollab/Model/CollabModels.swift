public import Foundation

/// A cmux team surfaced in the Team Switcher (sourced from `CloudAuth.activeTeam`).
public nonisolated struct CollabTeam: Sendable, Hashable, Identifiable, Codable {
    /// Opaque team identifier (matches the authenticated tenant on `/v1/collab`).
    public var id: String
    /// Human-readable team display name.
    public var name: String
    /// Whether this team represents the signed-in user's personal team.
    public var isPersonal: Bool
    /// Aggregate unread count across channels in the team's shared remote workspaces.
    public var unreadCount: Int

    /// Creates a team switcher entry.
    public init(
        id: String,
        name: String,
        isPersonal: Bool = false,
        unreadCount: Int = 0
    ) {
        self.id = id
        self.name = name
        self.isPersonal = isPersonal
        self.unreadCount = unreadCount
    }

    /// Two-letter monogram rendered in the team switcher rail tile.
    public var monogram: String {
        let words = name.split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "_" })
        if words.count >= 2, let first = words[0].first, let second = words[1].first {
            return String([first, second]).uppercased()
        }
        let prefix = name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2)
        return prefix.isEmpty ? "T" : String(prefix).uppercased()
    }
}

/// A channel inside an explicitly shared remote workspace (`GET/POST /v1/collab/workspaces/{id}/channels`).
public nonisolated struct CollabChannel: Sendable, Hashable, Identifiable, Codable {
    /// Server-assigned opaque channel identifier (`channel_id`).
    public var id: String
    /// Owning shared remote workspace identifier (`workspace_id`).
    public var workspaceID: String
    /// Channel name (1-80 characters, no control characters).
    public var name: String
    /// Channel creation timestamp.
    public var createdAt: Date?
    /// Highest event sequence number observed for this channel.
    public var latestSeq: Int64
    /// Highest event sequence number read by the current user on this client.
    public var lastReadSeq: Int64
    /// Number of unread `message` events newer than ``lastReadSeq``.
    public var unreadCount: Int

    /// Creates a channel model.
    public init(
        id: String,
        workspaceID: String,
        name: String,
        createdAt: Date? = nil,
        latestSeq: Int64 = 0,
        lastReadSeq: Int64 = 0,
        unreadCount: Int = 0
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.name = name
        self.createdAt = createdAt
        self.latestSeq = latestSeq
        self.lastReadSeq = lastReadSeq
        self.unreadCount = unreadCount
    }

    /// Channel title with a leading `#` prefix.
    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "#general" }
        return trimmed.hasPrefix("#") ? trimmed : "#\(trimmed)"
    }
}

/// Opaque resource collaboration metadata carried inside a `collaboration` event body.
///
/// Never contains terminal I/O, filesystem paths, environment variables, credentials, or secrets.
public nonisolated struct CollabCollaborationBody: Sendable, Hashable, Codable {
    /// Selection range within an opaque collaborative resource.
    public struct Selection: Sendable, Hashable, Codable {
        /// Inclusive start offset.
        public var start: Int
        /// Exclusive end offset.
        public var end: Int

        /// Creates a selection range.
        public init(start: Int, end: Int) {
            self.start = start
            self.end = end
        }
    }

    /// Opaque server/client resource identifier (for example `"doc_01"`).
    public var resourceID: String
    /// Operation name (for example `"selection"`, `"focus"`, `"cursor"`).
    public var operation: String
    /// Optional selection range for the operation.
    public var selection: Selection?

    /// Creates a collaboration event payload.
    public init(resourceID: String, operation: String, selection: Selection? = nil) {
        self.resourceID = resourceID
        self.operation = operation
        self.selection = selection
    }

    enum CodingKeys: String, CodingKey {
        case resourceID = "resource_id"
        case operation
        case selection
    }
}
