public import Foundation

/// Ephemeral availability state carried in WebSocket `presence` frames (`contract.md` §4).
public nonisolated enum CollabPresenceState: String, Sendable, Hashable, Codable, CaseIterable {
    case online
    case away
    case offline
}

/// A room-local presence record for a collaborator in the active channel.
public nonisolated struct CollabPresenceMember: Sendable, Hashable, Identifiable, Codable {
    /// Collaborator's opaque user identifier (`user_id`).
    public var id: String
    /// Display label (falls back to `id` when no profile display name is cached).
    public var displayName: String
    /// Current availability (`online`, `away`, `offline`).
    public var state: CollabPresenceState
    /// Most recent collaboration resource update from this user, if any.
    public var lastCollaboration: CollabCollaborationBody?
    /// Optional channel scope for quiet primary-sidebar presence (`contract.md` §8.3).
    public var channelID: String?
    /// Optional thread scope for quiet primary-sidebar presence (`contract.md` §8.3).
    public var threadID: String?
    /// Optional linked workspace scope for quiet primary-sidebar presence (`contract.md` §8.3).
    public var workspaceID: String?
    /// Timestamp of the last observed presence or event update.
    public var updatedAt: Date?

    /// Creates a room presence entry.
    public init(
        id: String,
        displayName: String? = nil,
        state: CollabPresenceState = .online,
        lastCollaboration: CollabCollaborationBody? = nil,
        channelID: String? = nil,
        threadID: String? = nil,
        workspaceID: String? = nil,
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.displayName = displayName ?? id
        self.state = state
        self.lastCollaboration = lastCollaboration
        self.channelID = channelID
        self.threadID = threadID
        self.workspaceID = workspaceID
        self.updatedAt = updatedAt
    }

    /// Two-letter monogram for avatar circles.
    public var monogram: String {
        let parts = displayName.split(whereSeparator: { $0.isWhitespace || $0 == "_" || $0 == "-" })
        if parts.count >= 2, let first = parts[0].first, let second = parts[1].first {
            return String([first, second]).uppercased()
        }
        let prefix = displayName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2)
        return prefix.isEmpty ? "?" : String(prefix).uppercased()
    }
}

/// Ordered durable channel event (`GET/POST .../events`, WS `t: "event"`).
public nonisolated struct CollabChannelEvent: Sendable, Hashable, Identifiable {
    /// Supported v1 event kinds (`contract.md` §3).
    public enum Kind: String, Sendable, Hashable, Codable {
        case message
        case collaboration
        case presence
    }

    /// Typed event body matching `kind`.
    public enum Body: Sendable, Hashable {
        case message(text: String)
        case collaboration(CollabCollaborationBody)
        case presence(state: CollabPresenceState)
    }

    /// Local optimistic delivery lifecycle.
    public enum DeliveryState: String, Sendable, Hashable, Codable {
        case sending
        case sent
        case failed
    }

    /// Server event identifier (`event_id`, or temporary id while optimistic).
    public var id: String
    /// Strictly ascending sequence within the channel (`0` while optimistic).
    public var seq: Int64
    /// Client idempotency key (`idempotency_key`) used for deduplication and optimistic reconciliation.
    public var idempotencyKey: String
    /// Event kind (`message`, `collaboration`, `presence`).
    public var kind: Kind
    /// Authenticated actor identifier (`actor_id`).
    public var actorID: String
    /// Optional human-readable actor label.
    public var actorDisplayName: String
    /// Optional Section 9 project identifier (`project_id`).
    public var projectID: String?
    /// Optional Section 9 channel identifier (`channel_id`).
    public var channelID: String?
    /// Optional thread identifier when this event belongs to a thread under a project channel (`contract.md` §9).
    public var threadID: String?
    /// Optional Section 9 linked remote workspace identifier (`workspace_id`).
    public var workspaceID: String?
    /// True when this event was authored by the channel's isolated Chief context (`actor_kind == "chief"`).
    public var isChiefActor: Bool
    /// Typed event payload.
    public var body: Body
    /// Event creation timestamp.
    public var createdAt: Date
    /// Delivery state for optimistic UI feedback.
    public var deliveryState: DeliveryState

    /// Creates a channel event.
    public init(
        id: String,
        seq: Int64,
        idempotencyKey: String,
        kind: Kind,
        actorID: String,
        actorDisplayName: String? = nil,
        projectID: String? = nil,
        channelID: String? = nil,
        threadID: String? = nil,
        workspaceID: String? = nil,
        isChiefActor: Bool = false,
        body: Body,
        createdAt: Date = Date(),
        deliveryState: DeliveryState = .sent
    ) {
        self.id = id
        self.seq = seq
        self.idempotencyKey = idempotencyKey
        self.kind = kind
        self.actorID = actorID
        self.actorDisplayName = actorDisplayName ?? actorID
        self.projectID = projectID
        self.channelID = channelID
        self.threadID = threadID
        self.workspaceID = workspaceID
        self.isChiefActor = isChiefActor
        self.body = body
        self.createdAt = createdAt
        self.deliveryState = deliveryState
    }

    /// Text content when `body` is `.message`, otherwise nil.
    public var messageText: String? {
        if case let .message(text) = body { return text }
        return nil
    }

    /// Collaboration update when `body` is `.collaboration`, otherwise nil.
    public var collaborationUpdate: CollabCollaborationBody? {
        if case let .collaboration(update) = body { return update }
        return nil
    }
}
