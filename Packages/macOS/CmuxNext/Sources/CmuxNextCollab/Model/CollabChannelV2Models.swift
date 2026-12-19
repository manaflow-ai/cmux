public import Foundation

/// Summary of a discussion thread nested inside a project channel (`contract.md` §8.1).
public nonisolated struct CollabThreadSummary: Sendable, Hashable, Identifiable, Codable {
    /// Server-assigned or derived opaque thread identifier (`thread_id`).
    public var id: String
    /// Parent channel identifier.
    public var channelID: String
    /// Short human-readable thread title shown in the primary sidebar tree and thread header.
    public var title: String
    /// Optional parent event identifier that spawned this thread.
    public var parentEventID: String?
    /// Number of durable replies in this thread.
    public var replyCount: Int
    /// Unread reply count for this thread.
    public var unreadCount: Int
    /// Timestamp of the latest reply in this thread.
    public var lastActivityAt: Date?

    /// Creates a thread summary.
    public init(
        id: String,
        channelID: String,
        title: String,
        parentEventID: String? = nil,
        replyCount: Int = 0,
        unreadCount: Int = 0,
        lastActivityAt: Date? = nil
    ) {
        self.id = id
        self.channelID = channelID
        self.title = title
        self.parentEventID = parentEventID
        self.replyCount = replyCount
        self.unreadCount = unreadCount
        self.lastActivityAt = lastActivityAt
    }
}

/// Isolated Chief context bound to one project channel (`contract.md` §8.1).
///
/// Tracks only that channel's durable metadata, threads, and explicitly linked remote workspaces —
/// never private local workspaces, terminal input/output, filesystem paths, env vars, or secrets.
public nonisolated struct CollabChannelChiefContext: Sendable, Hashable, Codable {
    /// Live activity state of this channel's Chief context.
    public enum Status: String, Sendable, Hashable, Codable {
        case idle
        case working
        case waiting
    }

    /// Opaque Chief context identifier scoped strictly to one project channel.
    public var contextID: String
    /// Display name shown in the channel Chief header (for example `"Chief (#platform)"`).
    public var displayName: String
    /// Brief description of what this channel's Chief tracks.
    public var scopeSummary: String
    /// Current Chief activity state for this channel.
    public var status: Status
    /// Explicitly linked shared remote workspace IDs visible in this channel's Chief scope.
    public var linkedWorkspaceIDs: [String]
    /// Timestamp of the last Chief context update.
    public var lastUpdatedAt: Date?

    /// Creates a channel-scoped Chief context.
    public init(
        contextID: String,
        displayName: String,
        scopeSummary: String,
        status: Status = .idle,
        linkedWorkspaceIDs: [String] = [],
        lastUpdatedAt: Date? = nil
    ) {
        self.contextID = contextID
        self.displayName = displayName
        self.scopeSummary = scopeSummary
        self.status = status
        self.linkedWorkspaceIDs = linkedWorkspaceIDs
        self.lastUpdatedAt = lastUpdatedAt
    }

    /// Builds a channel-scoped Chief context from a Section 9 opaque `chief_context` string label (`contract.md` §9).
    public static func fromOpaqueLabel(
        _ label: String,
        channelName: String,
        linkedWorkspaceIDs: [String]
    ) -> CollabChannelChiefContext {
        let displayChannel = channelName.hasPrefix("#") ? channelName : "#\(channelName)"
        let countLabel = linkedWorkspaceIDs.count == 1
            ? "1 authorized remote workspace"
            : "\(linkedWorkspaceIDs.count) authorized remote workspaces"
        return CollabChannelChiefContext(
            contextID: label,
            displayName: "Chief (\(displayChannel))",
            scopeSummary: "Context \(label) · \(countLabel). Local workspaces stay private.",
            status: .idle,
            linkedWorkspaceIDs: linkedWorkspaceIDs,
            lastUpdatedAt: nil
        )
    }

    /// Synthesizes a clean default isolated Chief context for a channel when the server omits `chief_context`.
    public static func defaultContext(for channel: CollabChannel) -> CollabChannelChiefContext {
        if let label = channel.chiefContextLabel, !label.isEmpty {
            return fromOpaqueLabel(
                label,
                channelName: channel.displayName,
                linkedWorkspaceIDs: channel.linkedWorkspaceIDs.isEmpty ? [channel.workspaceID] : channel.linkedWorkspaceIDs
            )
        }
        let linked = channel.linkedWorkspaceIDs.isEmpty ? [channel.workspaceID] : channel.linkedWorkspaceIDs
        let countLabel = linked.count == 1 ? "1 linked remote workspace" : "\(linked.count) linked remote workspaces"
        return CollabChannelChiefContext(
            contextID: "chief_ctx_\(channel.workspaceID)_\(channel.id)",
            displayName: "Chief (\(channel.displayName))",
            scopeSummary: "Isolated to \(channel.displayName) threads and \(countLabel). Local workspaces stay private.",
            status: .idle,
            linkedWorkspaceIDs: linked,
            lastUpdatedAt: channel.createdAt
        )
    }
}
