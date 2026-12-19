public import Foundation

extension CollabStore {
    /// Applies an integrated primary-sidebar variant (`.off` stops all sockets and tasks immediately).
    public func setSidebarVariant(_ variant: CollabSidebarVariant) {
        let wasEnabled = state.isEnabled
        var next = state
        if next.sidebarVariant != variant {
            next.sidebarVariant = variant
        }
        if wasEnabled != variant.isEnabled {
            reducer.setEnabled(variant.isEnabled, state: &next)
        }
        replaceState(next)
        guard wasEnabled != variant.isEnabled else { return }
        if !variant.isEnabled {
            stopRoomSocket()
        } else {
            syncFromBridge()
        }
    }

    /// Expands or collapses a project channel in the primary sidebar tree without stealing focus.
    public func toggleChannelExpanded(workspaceID: String, channelID: String) {
        guard state.isEnabled else { return }
        var next = state
        CollabStateReducer().toggleChannelExpanded(workspaceID: workspaceID, channelID: channelID, state: &next)
        replaceState(next)
    }

    /// Opens a specific thread inside a project channel, switching main area to that thread + channel Chief context.
    public func openThread(workspaceID: String, channelID: String, threadID: String) async {
        guard state.isEnabled else { return }
        var next = state
        CollabStateReducer().selectChannel(workspaceID: workspaceID, channelID: channelID, threadID: threadID, state: &next)
        replaceState(next)
        let key = CollabChannelKey(workspaceID: workspaceID, channelID: channelID)
        await backfillChannel(workspaceID: workspaceID, channelID: channelID, isInitial: state.eventsByChannel[key]?.isEmpty ?? true)
        if state.selectedWorkspace?.isRevoked != true {
            ensureRoomSocketRunning(for: key)
        }
    }

    /// Returns from a thread back to the parent project channel timeline.
    public func exitThread() {
        guard let wsID = state.selectedWorkspaceID, let chID = state.selectedChannelID else { return }
        var next = state
        CollabStateReducer().selectChannel(workspaceID: wsID, channelID: chID, threadID: nil, state: &next)
        replaceState(next)
    }

    /// Toggles visibility of the active channel's isolated Chief context drawer/bar.
    public func toggleChiefContextVisible() {
        var next = state
        next.chiefContextVisible.toggle()
        replaceState(next)
    }

    /// Switches main area to an explicitly linked shared remote workspace's existing cmux panes.
    ///
    /// Never admits local workspaces and never bypasses active share/membership checks.
    @discardableResult
    public func openLinkedWorkspace(id workspaceID: String) -> Bool {
        guard state.isEnabled else { return false }
        guard let workspace = state.sharedWorkspaces.first(where: { $0.id == workspaceID }),
              !workspace.isRevoked else {
            return false
        }
        var next = state
        CollabStateReducer().selectWorkspacePanes(workspaceID: workspace.id, state: &next)
        replaceState(next)
        return revealSharedWorkspaceInCmux(workspace)
    }

    /// Sends a message inside the active thread (or main channel timeline when `threadID == nil`).
    @discardableResult
    public func sendThreadMessage(
        _ text: String,
        threadID: String? = nil,
        idempotencyKey: String = UUID().uuidString
    ) async throws -> CollabChannelEvent? {
        try await appendEvent(body: .message(text: text), threadID: threadID ?? state.selectedThreadID, idempotencyKey: idempotencyKey)
    }

    /// Explicitly shares a remote workspace with `userID` at `role` (never allows local workspaces).
    @discardableResult
    public func shareRemoteWorkspace(
        workspaceID: String,
        userID: String,
        role: CollabWorkspaceRole,
        idempotencyKey: String = UUID().uuidString
    ) async throws -> CollabWorkspaceShare {
        guard state.isEnabled else { throw CollabError.featureDisabled }
        let share = try await client.shareWorkspace(
            workspaceID: workspaceID,
            localWorkspaceIDs: Set(state.privateLocalWorkspaces.map(\.id)),
            userID: userID,
            role: role,
            idempotencyKey: idempotencyKey
        )
        var next = state
        reducer.applyShareCreated(share, state: &next)
        replaceState(next)
        if let refreshed = try? await client.listWorkspaces() {
            var synced = state
            reducer.applyWorkspaces(refreshed, state: &synced)
            reducer.applyShareCreated(share, state: &synced)
            if synced.selectedWorkspaceID == nil { synced.selectedWorkspaceID = workspaceID }
            replaceState(synced)
            if state.channelsByWorkspace[workspaceID] == nil {
                await loadChannels(workspaceID: workspaceID, autoConnect: state.selectedWorkspaceID == workspaceID)
            }
        }
        return share
    }

    /// Revokes `userID`'s explicit share on `workspaceID`.
    public func revokeWorkspaceShare(workspaceID: String, userID: String) async throws {
        guard state.isEnabled else { throw CollabError.featureDisabled }
        let result = try await client.revokeShare(workspaceID: workspaceID, userID: userID)
        var next = state
        reducer.applyShareRevoked(workspaceID: result.workspaceID, userID: result.userID, memberEpoch: result.memberEpoch, state: &next)
        replaceState(next)
    }

    /// Navigates back to the user's personal local/remote workspace view in cmux.
    public func openPersonalWorkspace(id: String? = nil) { bridge?.showPersonalWorkspace(id: id) }

    /// Reveals the underlying remote workspace in cmux when connected locally (without implicit terminal access).
    @discardableResult
    public func revealSharedWorkspaceInCmux(_ workspace: CollabSharedWorkspace) -> Bool {
        guard !workspace.isRevoked else { return false }
        return bridge?.revealRemoteWorkspace(remoteWorkspaceID: workspace.remoteWorkspaceID) ?? false
    }
}
