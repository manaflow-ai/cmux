public import Foundation

/// Composite key identifying a channel within an explicitly shared remote workspace.
public nonisolated struct CollabChannelKey: Sendable, Hashable, Codable {
    /// Owning shared remote workspace identifier.
    public var workspaceID: String
    /// Channel identifier within the workspace.
    public var channelID: String

    /// Creates a composite channel key.
    public init(workspaceID: String, channelID: String) {
        self.workspaceID = workspaceID
        self.channelID = channelID
    }
}

/// Which main-area surface is currently active for the collaboration sidebar selection.
public nonisolated enum CollabActiveSurface: Sendable, Equatable {
    /// Showing the selected project channel's chat and isolated Chief context.
    case channelChat
    /// Showing a specific thread inside the selected project channel.
    case thread(String)
    /// Showing the existing cmux panes of a linked shared remote workspace.
    case workspacePanes(String)
}

/// Complete, pure client state for the isolated Teams & Collaboration module.
public nonisolated struct CollabState: Sendable, Equatable {
    /// Whether Teams & Channels is enabled (`sidebarVariant.isEnabled`).
    public var isEnabled: Bool
    /// Active integrated primary-sidebar presentation variant (`labs.teamsCollabStyle`, `.off` by default).
    public var sidebarVariant: CollabSidebarVariant
    /// Authenticated user identifier (for distinguishing own messages and presence).
    public var currentUserID: String?
    /// Authenticated user display name.
    public var currentUserDisplayName: String?
    /// Teams available in the switcher (synced with `CloudAuth.activeTeam`).
    public var teams: [CollabTeam]
    /// Currently active team identifier.
    public var selectedTeamID: String?
    /// Section 9 active collaboration projects returned by `GET /v1/collab/projects` (`contract.md` §9).
    public var projects: [CollabProject]
    /// Currently selected Section 9 project identifier, if any.
    public var selectedProjectID: String?
    /// Private local workspaces on this Mac (displayed for clarity, NEVER sent to `/v1/collab`).
    public var privateLocalWorkspaces: [CollabWorkspaceCandidate]
    /// Remote workspaces on connected remote hosts not yet shared in `/v1/collab`.
    public var privateRemoteWorkspaces: [CollabWorkspaceCandidate]
    /// Explicitly shared remote workspaces returned by `GET /v1/collab/workspaces`.
    public var sharedWorkspaces: [CollabSharedWorkspace]
    /// Currently selected shared remote workspace identifier.
    public var selectedWorkspaceID: String?
    /// Channels indexed by `workspace_id`.
    public var channelsByWorkspace: [String: [CollabChannel]]
    /// Currently selected channel identifier within `selectedWorkspaceID`.
    public var selectedChannelID: String?
    /// Currently selected thread identifier inside the active project channel (`nil` = main channel timeline).
    public var selectedThreadID: String?
    /// Which main-area surface is active (channel chat, thread, or existing workspace panes).
    public var activeSurface: CollabActiveSurface
    /// Project channels currently expanded in the primary sidebar tree.
    public var expandedChannelKeys: Set<CollabChannelKey>
    /// Whether the active channel's isolated Chief context drawer/strip is expanded.
    public var chiefContextVisible: Bool
    /// Ordered events (ascending by `seq`, optimistic rows at tail) per channel.
    public var eventsByChannel: [CollabChannelKey: [CollabChannelEvent]]
    /// Whether more historical events can be fetched per channel.
    public var hasMoreByChannel: [CollabChannelKey: Bool]
    /// Room-local ephemeral presence members per channel.
    public var presenceByChannel: [CollabChannelKey: [CollabPresenceMember]]
    /// Highest acknowledged `seq` observed per channel (used as `after=<seq>` cursor on reconnect).
    public var cursorByChannel: [CollabChannelKey: Int64]
    /// Current user's own presence selection.
    public var selfPresence: CollabPresenceState
    /// Active room WebSocket lifecycle state.
    public var connectionState: CollabConnectionState
    /// Non-fatal error banner message for the current view.
    public var lastError: String?
    /// Explicit revocation banner when access to a shared workspace was revoked live.
    public var revokedBanner: String?
    /// True while initial workspace/channel load is in flight.
    public var isLoading: Bool

    /// Creates an initial collaboration state (disabled by default).
    public init(isEnabled: Bool = false, sidebarVariant: CollabSidebarVariant? = nil) {
        let resolvedVariant = sidebarVariant ?? (isEnabled ? .integrated : .off)
        self.sidebarVariant = resolvedVariant
        self.isEnabled = resolvedVariant.isEnabled
        currentUserID = nil
        currentUserDisplayName = nil
        teams = []
        selectedTeamID = nil
        projects = []
        selectedProjectID = nil
        privateLocalWorkspaces = []
        privateRemoteWorkspaces = []
        sharedWorkspaces = []
        selectedWorkspaceID = nil
        channelsByWorkspace = [:]
        selectedChannelID = nil
        selectedThreadID = nil
        activeSurface = .channelChat
        expandedChannelKeys = []
        chiefContextVisible = true
        eventsByChannel = [:]
        hasMoreByChannel = [:]
        presenceByChannel = [:]
        cursorByChannel = [:]
        selfPresence = .online
        connectionState = isEnabled ? .idle : .disabled
        lastError = nil
        revokedBanner = nil
        isLoading = false
    }

    /// Currently active team object, if selected.
    public var selectedTeam: CollabTeam? {
        guard let selectedTeamID else { return teams.first }
        return teams.first { $0.id == selectedTeamID }
    }

    /// Currently selected shared remote workspace, if any.
    public var selectedWorkspace: CollabSharedWorkspace? {
        guard let selectedWorkspaceID else { return nil }
        return sharedWorkspaces.first { $0.id == selectedWorkspaceID }
    }

    /// Channels of the currently selected shared workspace.
    public var currentChannels: [CollabChannel] {
        guard let selectedWorkspaceID else { return [] }
        return channelsByWorkspace[selectedWorkspaceID] ?? []
    }

    /// Flat list of channels across all visible non-revoked shared remote workspaces in team context.
    public var flatTeamChannels: [(workspace: CollabSharedWorkspace, channel: CollabChannel)] {
        var result: [(workspace: CollabSharedWorkspace, channel: CollabChannel)] = []
        for workspace in sharedWorkspaces where !workspace.isRevoked {
            let channels = channelsByWorkspace[workspace.id] ?? []
            for channel in channels {
                result.append((workspace: workspace, channel: channel))
            }
        }
        return result
    }

    /// Currently selected channel model, if any.
    public var selectedChannel: CollabChannel? {
        guard let selectedChannelID else { return nil }
        return currentChannels.first { $0.id == selectedChannelID }
    }

    /// Resolves the Section 9 project-thread room target when the active channel belongs to a project with a thread
    /// and linked remote workspace; otherwise falls back to the legacy v1 workspace-channel target.
    public var activeRoomTarget: CollabRoomTarget? {
        guard let workspaceID = selectedWorkspaceID, !workspaceID.isEmpty,
              let channel = selectedChannel else { return nil }
        if let projectID = channel.projectID, !projectID.isEmpty,
           let threadID = selectedThreadID ?? channel.threads.first?.id, !threadID.isEmpty {
            return .projectThread(projectID: projectID, channelID: channel.id, threadID: threadID, workspaceID: workspaceID)
        }
        return .legacyChannel(workspaceID: workspaceID, channelID: channel.id)
    }

    /// Active composite channel key when both workspace and channel are selected.
    public var activeChannelKey: CollabChannelKey? {
        guard let workspaceID = selectedWorkspaceID, let channelID = selectedChannelID else { return nil }
        return CollabChannelKey(workspaceID: workspaceID, channelID: channelID)
    }

    /// Currently selected thread summary within the active project channel, if any.
    public var activeThread: CollabThreadSummary? {
        guard let selectedThreadID, let channel = selectedChannel else { return nil }
        return channel.threads.first { $0.id == selectedThreadID }
    }

    /// Ordered events for the active channel (all events across channel + threads).
    public var activeEvents: [CollabChannelEvent] {
        guard let key = activeChannelKey else { return [] }
        return eventsByChannel[key] ?? []
    }

    /// Events visible in the current stage view: thread replies when a thread is selected, else main channel timeline.
    public var visibleStageEvents: [CollabChannelEvent] {
        if let selectedThreadID {
            return activeEvents.filter { $0.threadID == selectedThreadID }
        }
        return activeEvents.filter { $0.threadID == nil }
    }

    /// Explicitly shared remote workspaces linked under `channel` that the caller currently has active access to.
    ///
    /// Enforces `contract.md` §8.1: linking a workspace ID never grants implicit access or exposes local workspaces.
    public func linkedWorkspaces(for channel: CollabChannel) -> [CollabSharedWorkspace] {
        let localIDs = Set(privateLocalWorkspaces.map(\.id))
        let visibleByID = Dictionary(uniqueKeysWithValues: sharedWorkspaces.map { ($0.id, $0) })
        var ordered: [CollabSharedWorkspace] = []
        var seen: Set<String> = []
        let candidateIDs = channel.linkedWorkspaceIDs.isEmpty ? [channel.workspaceID] : channel.linkedWorkspaceIDs
        for id in candidateIDs where !localIDs.contains(id) && seen.insert(id).inserted {
            if let ws = visibleByID[id] {
                ordered.append(ws)
            }
        }
        return ordered
    }

    /// Isolated Chief context for the currently selected project channel.
    public var activeChiefContext: CollabChannelChiefContext? {
        selectedChannel?.resolvedChiefContext
    }

    /// Quiet presence members relevant to a specific channel (falling back to room presence).
    public func presence(for key: CollabChannelKey) -> [CollabPresenceMember] {
        (presenceByChannel[key] ?? []).filter { $0.state != .offline }
    }

    /// Presence list for the active channel, online members first.
    public var activePresence: [CollabPresenceMember] {
        guard let key = activeChannelKey else { return [] }
        return (presenceByChannel[key] ?? []).sorted { lhs, rhs in
            let leftRank = lhs.state == .online ? 0 : (lhs.state == .away ? 1 : 2)
            let rightRank = rhs.state == .online ? 0 : (rhs.state == .away ? 1 : 2)
            if leftRank != rightRank { return leftRank < rightRank }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    /// Most recent collaboration updates per actor in the active channel.
    public var activeCollaborations: [String: CollabCollaborationBody] {
        var latest: [String: CollabCollaborationBody] = [:]
        for event in activeEvents {
            if case let .collaboration(update) = event.body {
                latest[event.actorID] = update
            }
        }
        return latest
    }

    /// Total unread message count across all channels and threads in all visible workspaces.
    public var totalUnreadCount: Int {
        channelsByWorkspace.values.flatMap { $0 }.reduce(0) { $0 + $1.totalUnreadCount }
    }
}
