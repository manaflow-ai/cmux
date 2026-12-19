public import Foundation
public import Observation

/// Main-actor observable coordinator owning Teams & Collaboration state, `/v1/collab` HTTP calls,
/// and the active channel room WebSocket.
///
/// Guarantees **zero network traffic while disabled**: toggling `setEnabled(false)` immediately cancels
/// in-flight tasks, disconnects any open room WebSocket, and refuses subsequent calls until re-enabled.
@MainActor @Observable
public final class CollabStore {
    /// Current observable collaboration state rendered by native AppKit views.
    public private(set) var state: CollabState
    /// App bridge providing real teams, local/remote workspaces, and workspace switching.
    @ObservationIgnored public weak var bridge: (any CollabAppBridge)?

    @ObservationIgnored private let client: CollabHTTPClient
    @ObservationIgnored private let socket: CollabRoomSocket
    @ObservationIgnored private let codec: CollabWireCodec
    @ObservationIgnored private let guardPolicy: CollabPrivacyGuard
    @ObservationIgnored private let reducer: CollabStateReducer
    @ObservationIgnored private var roomTask: Task<Void, Never>?
    @ObservationIgnored private var activeRoomKey: CollabChannelKey?

    /// Creates a collaboration store.
    public init(
        client: CollabHTTPClient,
        socket: CollabRoomSocket,
        isEnabled: Bool = false,
        codec: CollabWireCodec = CollabWireCodec(),
        guardPolicy: CollabPrivacyGuard = CollabPrivacyGuard(),
        reducer: CollabStateReducer = CollabStateReducer()
    ) {
        self.client = client
        self.socket = socket
        self.codec = codec
        self.guardPolicy = guardPolicy
        self.reducer = reducer
        state = CollabState(isEnabled: isEnabled)
    }

    /// Enables or disables collaboration live. Turning it off immediately stops all sockets and tasks.
    public func setEnabled(_ enabled: Bool) {
        guard state.isEnabled != enabled else { return }
        reducer.setEnabled(enabled, state: &state)
        if !enabled {
            stopRoomSocket()
        } else {
            syncFromBridge()
        }
    }

    /// Synchronizes local user, teams, and local/remote workspace lists from `bridge` without making network calls.
    public func syncFromBridge() {
        guard let bridge else { return }
        if let user = bridge.currentUser() {
            state.currentUserID = user.id
            state.currentUserDisplayName = user.displayName
        } else {
            state.currentUserID = nil
            state.currentUserDisplayName = nil
        }
        state.teams = bridge.availableTeams()
        let activeTeam = bridge.activeTeamID()
        if state.selectedTeamID != activeTeam {
            stopRoomSocket()
            reducer.switchTeam(to: activeTeam, state: &state)
        }
        let candidates = bridge.workspaceCandidates()
        state.privateLocalWorkspaces = candidates.filter { !$0.isEligibleForCollab }
        state.privateRemoteWorkspaces = guardPolicy.shareableRemoteWorkspaces(from: candidates)
    }

    /// Loads visible explicitly shared remote workspaces and their channels from `/v1/collab`.
    /// No-ops with zero traffic when disabled.
    public func refresh() async {
        guard state.isEnabled else { return }
        syncFromBridge()
        state.isLoading = true
        state.lastError = nil
        defer { state.isLoading = false }
        do {
            let workspaces = try await client.listWorkspaces()
            reducer.applyWorkspaces(workspaces, state: &state)
            for workspace in state.sharedWorkspaces where !workspace.isRevoked {
                let shouldConnect = workspace.id == state.selectedWorkspaceID
                await loadChannels(workspaceID: workspace.id, autoConnect: shouldConnect)
            }
        } catch let error as CollabError {
            handleError(error)
        } catch {
            state.lastError = error.localizedDescription
        }
    }

    /// Switches active team through the real app bridge (`CloudAuth.activeTeam`) and refreshes `/v1/collab`.
    public func selectTeam(id: String) async {
        guard state.isEnabled else { return }
        stopRoomSocket()
        if let bridge {
            do { try await bridge.selectTeam(id: id) } catch {
                state.lastError = error.localizedDescription
                return
            }
        }
        reducer.switchTeam(to: id, state: &state)
        await refresh()
    }

    /// Selects a shared remote workspace, fetches its channels, and joins the selected channel room.
    public func selectWorkspace(id: String) async {
        guard state.isEnabled else { return }
        guard state.selectedWorkspaceID != id || state.channelsByWorkspace[id] == nil else { return }
        stopRoomSocket()
        state.selectedWorkspaceID = id
        state.selectedChannelID = nil
        state.revokedBanner = nil
        state.lastError = nil
        await loadChannels(workspaceID: id, autoConnect: true)
    }

    /// Fetches channels for `workspaceID` and optionally connects to the active channel room.
    public func loadChannels(workspaceID: String, autoConnect: Bool = false) async {
        guard state.isEnabled else { return }
        do {
            let channels = try await client.listChannels(workspaceID: workspaceID)
            reducer.applyChannels(channels, workspaceID: workspaceID, state: &state)
            if autoConnect, let channelID = state.selectedChannelID, state.selectedWorkspaceID == workspaceID {
                await openChannel(workspaceID: workspaceID, channelID: channelID)
            }
        } catch let error as CollabError {
            handleError(error, workspaceID: workspaceID)
        } catch {
            state.lastError = error.localizedDescription
        }
    }

    /// Creates a channel in the active shared remote workspace (`POST /v1/collab/workspaces/{id}/channels`).
    @discardableResult
    public func createChannel(name: String, workspaceID: String? = nil) async throws -> CollabChannel {
        guard state.isEnabled else { throw CollabError.featureDisabled }
        guard let targetWorkspace = workspaceID ?? state.selectedWorkspaceID else {
            throw CollabError.invalidRequestFallback("Select a shared remote workspace first.")
        }
        let channel = try await client.createChannel(workspaceID: targetWorkspace, name: name)
        var existing = state.channelsByWorkspace[targetWorkspace] ?? []
        if !existing.contains(where: { $0.id == channel.id }) {
            existing.append(channel)
            reducer.applyChannels(existing, workspaceID: targetWorkspace, state: &state)
        }
        await openChannel(workspaceID: targetWorkspace, channelID: channel.id)
        return channel
    }

    /// Selects a channel, backfills ordered history from its cursor, and starts its live WebSocket room.
    public func openChannel(workspaceID: String, channelID: String) async {
        guard state.isEnabled else { return }
        let key = CollabChannelKey(workspaceID: workspaceID, channelID: channelID)
        reducer.selectChannel(workspaceID: workspaceID, channelID: channelID, state: &state)
        await backfillChannel(workspaceID: workspaceID, channelID: channelID, isInitial: state.eventsByChannel[key]?.isEmpty ?? true)
        if state.selectedWorkspace?.isRevoked != true {
            startRoomSocket(for: key)
        }
    }

    /// Fetches ordered events after the stored cursor (`GET .../events?after=<cursor>&limit=100`).
    public func backfillChannel(workspaceID: String, channelID: String, after explicitCursor: Int64? = nil, limit: Int = 100, isInitial: Bool = false) async {
        guard state.isEnabled else { return }
        let key = CollabChannelKey(workspaceID: workspaceID, channelID: channelID)
        let cursor = explicitCursor ?? (state.cursorByChannel[key] ?? 0)
        do {
            let page = try await client.backfillEvents(workspaceID: workspaceID, channelID: channelID, after: cursor, limit: limit)
            reducer.mergeEvents(page.events, key: key, hasMore: page.hasMore, isInitialBackfill: isInitial, state: &state)
            state.cursorByChannel[key] = max(state.cursorByChannel[key] ?? 0, page.nextAfter)
        } catch let error as CollabError {
            handleError(error, workspaceID: workspaceID)
        } catch {
            state.lastError = error.localizedDescription
        }
    }

    /// Sends a chat message to the active channel using an idempotency key and privacy validation.
    @discardableResult
    public func sendMessage(_ text: String, idempotencyKey: String = UUID().uuidString) async throws -> CollabChannelEvent? {
        try await appendEvent(body: .message(text: text), idempotencyKey: idempotencyKey)
    }

    /// Appends a live collaboration metadata update (`kind: "collaboration"`) to the active channel.
    @discardableResult
    public func sendCollaborationUpdate(_ update: CollabCollaborationBody, idempotencyKey: String = UUID().uuidString) async throws -> CollabChannelEvent? {
        try await appendEvent(body: .collaboration(update), idempotencyKey: idempotencyKey)
    }

    /// Appends a durable event (`message` or `collaboration`) via HTTP `POST .../events` (`contract.md` §3–4).
    /// Presence is ephemeral over WebSocket and is never sent to this endpoint.
    @discardableResult
    public func appendEvent(body: CollabChannelEvent.Body, idempotencyKey: String = UUID().uuidString) async throws -> CollabChannelEvent? {
        guard state.isEnabled else { throw CollabError.featureDisabled }
        guard let key = state.activeChannelKey else {
            throw CollabError.rejectedPayload("Select a channel before sending.")
        }
        guard state.selectedWorkspace?.isRevoked != true else {
            throw CollabError.server(status: 410, code: .revoked, rawCode: "collab.revoked", message: "Access to this workspace was revoked.")
        }
        if case .presence = body {
            throw CollabError.rejectedPayload("Presence is ephemeral and must use updatePresence(_:), not POST /events.")
        }
        try guardPolicy.validateEventBody(body)
        let kind: CollabChannelEvent.Kind = switch body {
        case .message: .message
        case .collaboration: .collaboration
        case .presence: .presence
        }
        let optimistic = CollabChannelEvent(
            id: "pending-\(idempotencyKey)",
            seq: 0,
            idempotencyKey: idempotencyKey,
            kind: kind,
            actorID: state.currentUserID ?? "me",
            actorDisplayName: state.currentUserDisplayName ?? state.currentUserID ?? "You",
            body: body,
            createdAt: Date(),
            deliveryState: .sending
        )
        reducer.insertOptimisticEvent(optimistic, key: key, state: &state)
        do {
            let canonical = try await client.appendEvent(
                workspaceID: key.workspaceID,
                channelID: key.channelID,
                idempotencyKey: idempotencyKey,
                body: body
            )
            reducer.mergeEvents([canonical], key: key, state: &state)
            return canonical
        } catch let error as CollabError {
            reducer.markOptimisticFailed(idempotencyKey: idempotencyKey, key: key, error: error.diagnosticMessage, state: &state)
            handleError(error, workspaceID: key.workspaceID)
            throw error
        } catch {
            reducer.markOptimisticFailed(idempotencyKey: idempotencyKey, key: key, error: error.localizedDescription, state: &state)
            throw error
        }
    }

    /// Broadcasts ephemeral presence (`online`, `away`, `offline`) on the active room WebSocket.
    public func updatePresence(_ newState: CollabPresenceState) async {
        state.selfPresence = newState
        guard state.isEnabled, case .connected = state.connectionState else { return }
        guard let frame = try? codec.encodeWebSocketPresenceFrame(state: newState) else { return }
        _ = try? await socket.sendFrame(frame)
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
        reducer.applyShareCreated(share, state: &state)
        // Refresh visible workspaces so a first remote share from empty state syncs server metadata & channels.
        if let refreshed = try? await client.listWorkspaces() {
            reducer.applyWorkspaces(refreshed, state: &state)
            reducer.applyShareCreated(share, state: &state)
            if state.selectedWorkspaceID == nil { state.selectedWorkspaceID = workspaceID }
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
        reducer.applyShareRevoked(workspaceID: result.workspaceID, userID: result.userID, memberEpoch: result.memberEpoch, state: &state)
    }

    /// Forces a clean disconnect of the current room socket (triggers reconnect + cursor backfill when enabled).
    public func simulateReconnect() { socket.disconnectCurrent() }

    /// Stops any active room WebSocket task cleanly.
    public func stopRoomSocket() {
        roomTask?.cancel()
        roomTask = nil
        activeRoomKey = nil
        socket.disconnectCurrent()
        if state.isEnabled, case .connected = state.connectionState { state.connectionState = .idle }
    }

    /// Navigates back to the user's personal local/remote workspace view in cmux.
    public func openPersonalWorkspace(id: String? = nil) { bridge?.showPersonalWorkspace(id: id) }

    /// Reveals the underlying remote workspace in cmux when connected locally (without implicit terminal access).
    @discardableResult
    public func revealSharedWorkspaceInCmux(_ workspace: CollabSharedWorkspace) -> Bool {
        guard !workspace.isRevoked else { return false }
        return bridge?.revealRemoteWorkspace(remoteWorkspaceID: workspace.remoteWorkspaceID) ?? false
    }

    /// Clears the current non-fatal error notice.
    public func clearError() { state.lastError = nil }

    /// Seeds deterministic preview/capture state without touching production endpoints (DEBUG/testing).
    public func applyPreviewState(_ preview: CollabState) {
        stopRoomSocket()
        state = preview
    }

    // MARK: - Room WebSocket handling

    private func cursorForChannel(_ key: CollabChannelKey) -> Int64 {
        state.cursorByChannel[key] ?? 0
    }

    private func startRoomSocket(for key: CollabChannelKey) {
        stopRoomSocket()
        guard state.isEnabled else { return }
        activeRoomKey = key
        let roomSocket = socket
        roomTask = Task { [weak self] in
            await roomSocket.run(
                workspaceID: key.workspaceID,
                channelID: key.channelID,
                cursor: { [weak self] in
                    await self?.cursorForChannel(key) ?? 0
                },
                handler: { [weak self] event in
                    await self?.handleSocketEvent(event, for: key)
                }
            )
        }
    }

    private func handleSocketEvent(_ event: CollabRoomSocket.Event, for key: CollabChannelKey) {
        guard state.isEnabled, activeRoomKey == key else { return }
        switch event {
        case let .state(connState):
            if case let .revoked(reason, epoch) = connState {
                reducer.applyRevoked(workspaceID: key.workspaceID, reason: reason, memberEpoch: epoch, state: &state)
            } else {
                state.connectionState = connState
            }
        case let .frame(frame):
            switch frame {
            case let .hello(_, _, memberEpoch, _):
                state.connectionState = .connected(memberEpoch: memberEpoch)
                if let idx = state.sharedWorkspaces.firstIndex(where: { $0.id == key.workspaceID }) {
                    state.sharedWorkspaces[idx].memberEpoch = max(state.sharedWorkspaces[idx].memberEpoch, memberEpoch)
                }
                // Announce self presence once connected.
                let presence = state.selfPresence
                Task { [weak self] in await self?.updatePresence(presence) }
            case let .event(channelEvent):
                reducer.mergeEvents([channelEvent], key: key, state: &state)
            case let .ack(idempotencyKey, seq, eventID):
                reducer.applyAck(idempotencyKey: idempotencyKey, seq: seq, eventID: eventID, key: key, state: &state)
            case let .presence(userID, presenceState):
                reducer.applyPresence(userID: userID, presenceState: presenceState, key: key, state: &state)
            case let .error(code, message):
                state.lastError = "\(code): \(message)"
            case let .revoked(reason, memberEpoch):
                reducer.applyRevoked(workspaceID: key.workspaceID, reason: reason, memberEpoch: memberEpoch, state: &state)
            case .ignored:
                break
            }
        }
    }

    private func handleError(_ error: CollabError, workspaceID: String? = nil) {
        if error.isRevoked, let workspaceID {
            reducer.applyRevoked(workspaceID: workspaceID, reason: error.diagnosticMessage, memberEpoch: nil, state: &state)
            stopRoomSocket()
            return
        }
        state.lastError = error.diagnosticMessage
    }
}

private extension CollabError {
    static func invalidRequestFallback(_ message: String) -> CollabError {
        .server(status: 400, code: .invalidRequest, rawCode: CollabErrorCode.invalidRequest.rawValue, message: message)
    }
}
