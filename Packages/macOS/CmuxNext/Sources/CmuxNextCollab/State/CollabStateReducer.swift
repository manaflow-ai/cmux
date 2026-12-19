public import Foundation

/// Pure, deterministic state transitions for `CollabState` (unit-testable without network or UI).
public nonisolated struct CollabStateReducer: Sendable {
    /// Creates a state reducer.
    public init() {}

    /// Applies an enabled/disabled toggle; disabling clears active connections and transient errors.
    public func setEnabled(_ enabled: Bool, state: inout CollabState) {
        state.isEnabled = enabled
        if !enabled {
            state.connectionState = .disabled
            state.presenceByChannel = [:]
            state.lastError = nil
            state.isLoading = false
        } else if state.connectionState == .disabled {
            state.connectionState = .idle
        }
    }

    /// Resets tenant-scoped collaboration state when switching teams.
    public func switchTeam(to teamID: String?, state: inout CollabState) {
        guard state.selectedTeamID != teamID else { return }
        state.selectedTeamID = teamID
        state.sharedWorkspaces = []
        state.selectedWorkspaceID = nil
        state.channelsByWorkspace = [:]
        state.selectedChannelID = nil
        state.selectedThreadID = nil
        state.activeSurface = .channelChat
        state.expandedChannelKeys = []
        state.eventsByChannel = [:]
        state.hasMoreByChannel = [:]
        state.presenceByChannel = [:]
        state.cursorByChannel = [:]
        state.lastError = nil
        state.revokedBanner = nil
        if state.isEnabled { state.connectionState = .idle }
    }

    /// Replaces the visible shared remote workspace list while preserving known local share metadata.
    public func applyWorkspaces(_ workspaces: [CollabSharedWorkspace], state: inout CollabState) {
        let existingByID = Dictionary(uniqueKeysWithValues: state.sharedWorkspaces.map { ($0.id, $0) })
        state.sharedWorkspaces = workspaces.map { incoming in
            var merged = incoming
            if let old = existingByID[incoming.id], merged.shares.isEmpty {
                merged.shares = old.shares
            }
            return merged
        }
        if let selected = state.selectedWorkspaceID,
           !state.sharedWorkspaces.contains(where: { $0.id == selected }) {
            state.selectedWorkspaceID = state.sharedWorkspaces.first?.id
            state.selectedChannelID = nil
        } else if state.selectedWorkspaceID == nil {
            state.selectedWorkspaceID = state.sharedWorkspaces.first?.id
        }
        state.revokedBanner = nil
        state.lastError = nil
    }

    /// Updates channels for a workspace, preserving unread and sequence cursors.
    public func applyChannels(_ channels: [CollabChannel], workspaceID: String, state: inout CollabState) {
        let existing = Dictionary(uniqueKeysWithValues: (state.channelsByWorkspace[workspaceID] ?? []).map { ($0.id, $0) })
        let merged = channels.map { channel -> CollabChannel in
            guard let previous = existing[channel.id] else { return channel }
            var copy = channel
            copy.latestSeq = max(channel.latestSeq, previous.latestSeq)
            copy.lastReadSeq = previous.lastReadSeq
            copy.unreadCount = max(channel.unreadCount, previous.unreadCount)
            if copy.threads.isEmpty && !previous.threads.isEmpty { copy.threads = previous.threads }
            if copy.linkedWorkspaceIDs.count <= 1 && previous.linkedWorkspaceIDs.count > 1 {
                copy.linkedWorkspaceIDs = previous.linkedWorkspaceIDs
            }
            if copy.chiefContext == nil { copy.chiefContext = previous.chiefContext }
            return copy
        }
        state.channelsByWorkspace[workspaceID] = merged
        if state.selectedWorkspaceID == workspaceID {
            if let current = state.selectedChannelID, !merged.contains(where: { $0.id == current }) {
                state.selectedChannelID = merged.first?.id
                state.selectedThreadID = nil
            } else if state.selectedChannelID == nil {
                state.selectedChannelID = merged.first?.id
            }
            if let activeID = state.selectedChannelID {
                state.expandedChannelKeys.insert(CollabChannelKey(workspaceID: workspaceID, channelID: activeID))
            }
        }
    }

    /// Marks `channelID` (and optional `threadID`) in `workspaceID` as selected and clears unread counts.
    public func selectChannel(workspaceID: String, channelID: String, threadID: String? = nil, state: inout CollabState) {
        state.selectedWorkspaceID = workspaceID
        state.selectedChannelID = channelID
        state.selectedThreadID = threadID
        state.activeSurface = threadID.map(CollabActiveSurface.thread) ?? .channelChat
        state.expandedChannelKeys.insert(CollabChannelKey(workspaceID: workspaceID, channelID: channelID))
        state.revokedBanner = nil
        state.lastError = nil
        markRead(workspaceID: workspaceID, channelID: channelID, threadID: threadID, state: &state)
    }

    /// Toggles expand/collapse of a project channel in the primary sidebar tree.
    public func toggleChannelExpanded(workspaceID: String, channelID: String, state: inout CollabState) {
        let key = CollabChannelKey(workspaceID: workspaceID, channelID: channelID)
        if state.expandedChannelKeys.contains(key) {
            state.expandedChannelKeys.remove(key)
        } else {
            state.expandedChannelKeys.insert(key)
        }
    }

    /// Switches main-area surface to an explicitly shared remote workspace's existing panes.
    public func selectWorkspacePanes(workspaceID: String, state: inout CollabState) {
        state.activeSurface = .workspacePanes(workspaceID)
        state.revokedBanner = nil
    }

    /// Clears unread count for a channel (or a specific thread inside it) up to its latest sequence.
    public func markRead(workspaceID: String, channelID: String, threadID: String? = nil, state: inout CollabState) {
        guard var list = state.channelsByWorkspace[workspaceID],
              let idx = list.firstIndex(where: { $0.id == channelID }) else { return }
        let key = CollabChannelKey(workspaceID: workspaceID, channelID: channelID)
        let cursor = max(list[idx].latestSeq, state.cursorByChannel[key] ?? 0)
        list[idx].latestSeq = cursor
        list[idx].lastReadSeq = cursor
        if let threadID, let tIdx = list[idx].threads.firstIndex(where: { $0.id == threadID }) {
            list[idx].threads[tIdx].unreadCount = 0
        } else {
            list[idx].unreadCount = 0
        }
        state.channelsByWorkspace[workspaceID] = list
        recomputeTeamUnread(state: &state)
    }

    /// Inserts an optimistic local event ahead of server confirmation.
    public func insertOptimisticEvent(_ event: CollabChannelEvent, key: CollabChannelKey, state: inout CollabState) {
        var list = state.eventsByChannel[key] ?? []
        if !list.contains(where: { $0.idempotencyKey == event.idempotencyKey }) {
            list.append(event)
            state.eventsByChannel[key] = list
        }
    }

    /// Marks an optimistic send as failed so the UI can surface the failure clearly.
    public func markOptimisticFailed(idempotencyKey: String, key: CollabChannelKey, error: String, state: inout CollabState) {
        guard var list = state.eventsByChannel[key],
              let idx = list.firstIndex(where: { $0.idempotencyKey == idempotencyKey && $0.seq == 0 }) else {
            state.lastError = error
            return
        }
        list[idx].deliveryState = .failed
        state.eventsByChannel[key] = list
        state.lastError = error
    }

    /// Merges ordered durable events (from HTTP backfill or live WebSocket `event` frames) with zero duplicates.
    public func mergeEvents(
        _ incoming: [CollabChannelEvent],
        key: CollabChannelKey,
        hasMore: Bool? = nil,
        isInitialBackfill: Bool = false,
        state: inout CollabState
    ) {
        var existing = state.eventsByChannel[key] ?? []
        var newUnreadMessages = 0
        let isViewingChannel = state.activeChannelKey == key

        for event in incoming {
            if let optimisticIdx = existing.firstIndex(where: { $0.idempotencyKey == event.idempotencyKey }) {
                existing[optimisticIdx] = event
                continue
            }
            if let sameSeqIdx = existing.firstIndex(where: { $0.seq > 0 && ($0.seq == event.seq || $0.id == event.id) }) {
                existing[sameSeqIdx] = event
                continue
            }
            existing.append(event)
            if !isInitialBackfill && !isViewingChannel && event.kind == .message && event.actorID != state.currentUserID {
                newUnreadMessages += 1
            }
        }

        existing.sort { lhs, rhs in
            if lhs.seq > 0 && rhs.seq > 0 { return lhs.seq < rhs.seq }
            if lhs.seq > 0 { return true }
            if rhs.seq > 0 { return false }
            return lhs.createdAt < rhs.createdAt
        }
        state.eventsByChannel[key] = existing
        if let hasMore { state.hasMoreByChannel[key] = hasMore }

        let highestSeq = existing.lazy.filter { $0.seq > 0 }.map(\.seq).max() ?? (state.cursorByChannel[key] ?? 0)
        state.cursorByChannel[key] = max(state.cursorByChannel[key] ?? 0, highestSeq)

        if var channels = state.channelsByWorkspace[key.workspaceID],
           let idx = channels.firstIndex(where: { $0.id == key.channelID }) {
            channels[idx].latestSeq = max(channels[idx].latestSeq, highestSeq)
            if isViewingChannel || isInitialBackfill {
                channels[idx].lastReadSeq = max(channels[idx].lastReadSeq, highestSeq)
                channels[idx].unreadCount = 0
            } else {
                channels[idx].unreadCount += newUnreadMessages
            }
            state.channelsByWorkspace[key.workspaceID] = channels
            recomputeTeamUnread(state: &state)
        }
    }

    /// Reconciles an `ack` WebSocket frame with its matching optimistic event.
    public func applyAck(idempotencyKey: String, seq: Int64, eventID: String, key: CollabChannelKey, state: inout CollabState) {
        guard var list = state.eventsByChannel[key],
              let idx = list.firstIndex(where: { $0.idempotencyKey == idempotencyKey }) else { return }
        list[idx].id = eventID
        list[idx].seq = seq
        list[idx].deliveryState = .sent
        list.sort { lhs, rhs in
            if lhs.seq > 0 && rhs.seq > 0 { return lhs.seq < rhs.seq }
            if lhs.seq > 0 { return true }
            if rhs.seq > 0 { return false }
            return lhs.createdAt < rhs.createdAt
        }
        state.eventsByChannel[key] = list
        state.cursorByChannel[key] = max(state.cursorByChannel[key] ?? 0, seq)
    }

    /// Applies an ephemeral `presence` frame in the room without storing it in durable history.
    public func applyPresence(userID: String, presenceState: CollabPresenceState, key: CollabChannelKey, state: inout CollabState) {
        var list = state.presenceByChannel[key] ?? []
        if let idx = list.firstIndex(where: { $0.id == userID }) {
            list[idx].state = presenceState
            list[idx].updatedAt = Date()
        } else {
            list.append(CollabPresenceMember(id: userID, displayName: userID, state: presenceState, updatedAt: Date()))
        }
        state.presenceByChannel[key] = list
    }

    /// Applies live membership revocation: marks workspace revoked, purges room presence and active channel data.
    public func applyRevoked(workspaceID: String, reason: String, memberEpoch: Int?, state: inout CollabState) {
        if let idx = state.sharedWorkspaces.firstIndex(where: { $0.id == workspaceID }) {
            state.sharedWorkspaces[idx].isRevoked = true
            state.sharedWorkspaces[idx].revokedReason = reason
            if let memberEpoch { state.sharedWorkspaces[idx].memberEpoch = max(state.sharedWorkspaces[idx].memberEpoch, memberEpoch) }
        }
        for key in state.presenceByChannel.keys where key.workspaceID == workspaceID {
            state.presenceByChannel.removeValue(forKey: key)
        }
        state.connectionState = .revoked(reason: reason, memberEpoch: memberEpoch)
        state.revokedBanner = "Access to this shared workspace was revoked (\(reason))."
    }

    /// Records a new explicit share row on the owner's workspace view (upserting if created from empty state).
    public func applyShareCreated(_ share: CollabWorkspaceShare, state: inout CollabState) {
        if let idx = state.sharedWorkspaces.firstIndex(where: { $0.id == share.workspaceID }) {
            state.sharedWorkspaces[idx].memberEpoch = max(state.sharedWorkspaces[idx].memberEpoch, share.memberEpoch)
            state.sharedWorkspaces[idx].isRevoked = false
            state.sharedWorkspaces[idx].revokedReason = nil
            if let shareIdx = state.sharedWorkspaces[idx].shares.firstIndex(where: { $0.userID == share.userID }) {
                state.sharedWorkspaces[idx].shares[shareIdx] = share
            } else {
                state.sharedWorkspaces[idx].shares.append(share)
            }
        } else {
            let candidate = state.privateRemoteWorkspaces.first(where: { $0.id == share.workspaceID })
            let created = CollabSharedWorkspace(
                id: share.workspaceID,
                remoteWorkspaceID: share.workspaceID,
                displayName: candidate?.title ?? share.workspaceID,
                role: .owner,
                memberEpoch: share.memberEpoch,
                createdAt: share.createdAt,
                shares: [share]
            )
            state.sharedWorkspaces.append(created)
            if state.selectedWorkspaceID == nil {
                state.selectedWorkspaceID = created.id
            }
        }
    }

    /// Updates the owner's workspace share list after revoking `userID`.
    public func applyShareRevoked(workspaceID: String, userID: String, memberEpoch: Int, state: inout CollabState) {
        guard let idx = state.sharedWorkspaces.firstIndex(where: { $0.id == workspaceID }) else { return }
        state.sharedWorkspaces[idx].memberEpoch = max(state.sharedWorkspaces[idx].memberEpoch, memberEpoch)
        if let shareIdx = state.sharedWorkspaces[idx].shares.firstIndex(where: { $0.userID == userID }) {
            state.sharedWorkspaces[idx].shares[shareIdx].revokedAt = Date()
            state.sharedWorkspaces[idx].shares[shareIdx].memberEpoch = memberEpoch
        }
    }

    private func recomputeTeamUnread(state: inout CollabState) {
        guard let teamID = state.selectedTeamID,
              let idx = state.teams.firstIndex(where: { $0.id == teamID }) else { return }
        state.teams[idx].unreadCount = state.totalUnreadCount
    }
}
