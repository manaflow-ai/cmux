public import Foundation

/// Section 9 primary project-first store flow (`contract.md` §9), with automatic fallback to the legacy v1 adapter.
extension CollabStore {
    /// Attempts to load via Section 9 `/v1/collab/projects` (projects -> channels -> authorized workspace links & threads).
    /// Returns `true` when Section 9 handled the refresh, or `false` when the server returned `404` (legacy v1 server).
    internal func tryRefreshSection9Projects() async throws -> Bool {
        let projects: [CollabProject]
        do {
            projects = try await client.listProjects()
        } catch let error as CollabError {
            if case let .server(status, _, _, _) = error, status == 404 {
                return false
            }
            throw error
        }

        // Also fetch visible explicitly shared remote workspaces so we carry display names, roles, and epochs.
        let visibleWorkspaces = (try? await client.listWorkspaces()) ?? []
        var workspaceMap = Dictionary(uniqueKeysWithValues: visibleWorkspaces.map { ($0.id, $0) })

        var next = state
        next.projects = projects
        if next.selectedProjectID == nil || !projects.contains(where: { $0.id == next.selectedProjectID }) {
            next.selectedProjectID = projects.first?.id
        }

        var channelsByWorkspace: [String: [CollabChannel]] = [:]
        for project in projects where !project.isRevoked {
            let channels = try await client.listProjectChannels(projectID: project.id)
            for var channel in channels {
                let links = (try? await client.listChannelWorkspaces(projectID: project.id, channelID: channel.id)) ?? []
                let threads = (try? await client.listProjectThreads(projectID: project.id, channelID: channel.id)) ?? []
                let localIDs = Set(next.privateLocalWorkspaces.map(\.id))
                let authorizedLinks = links.filter { !localIDs.contains($0.workspaceID) }
                for link in authorizedLinks where workspaceMap[link.workspaceID] == nil {
                    workspaceMap[link.workspaceID] = CollabSharedWorkspace(
                        id: link.workspaceID,
                        remoteWorkspaceID: link.remoteWorkspaceID,
                        displayName: link.displayName ?? link.workspaceID,
                        role: link.role ?? project.role,
                        memberEpoch: link.memberEpoch ?? project.memberEpoch,
                        createdAt: link.createdAt
                    )
                }
                let linkedIDs = authorizedLinks.map(\.workspaceID)
                let primaryWS = linkedIDs.first ?? ""
                channel.projectID = project.id
                channel.workspaceID = primaryWS
                channel.linkedWorkspaceIDs = linkedIDs
                channel.threads = threads
                if let label = channel.chiefContextLabel ?? project.chiefContext, !label.isEmpty {
                    channel.chiefContextLabel = label
                    channel.chiefContext = CollabChannelChiefContext.fromOpaqueLabel(
                        label,
                        channelName: channel.displayName,
                        linkedWorkspaceIDs: linkedIDs
                    )
                }
                if !primaryWS.isEmpty {
                    channelsByWorkspace[primaryWS, default: []].append(channel)
                }
            }
        }

        let orderedWorkspaces = Array(workspaceMap.values).sorted { $0.id < $1.id }
        reducer.applyWorkspaces(orderedWorkspaces, state: &next)
        for (wsID, list) in channelsByWorkspace {
            reducer.applyChannels(list, workspaceID: wsID, state: &next)
        }
        if let wsID = next.selectedWorkspaceID,
           let ch = (next.channelsByWorkspace[wsID] ?? []).first(where: { $0.id == next.selectedChannelID }) ?? next.channelsByWorkspace[wsID]?.first {
            next.selectedChannelID = ch.id
            next.expandedChannelKeys.insert(CollabChannelKey(workspaceID: wsID, channelID: ch.id))
            if next.selectedThreadID == nil, let firstThread = ch.threads.first?.id {
                next.selectedThreadID = firstThread
            }
        }
        replaceState(next)

        if let wsID = state.selectedWorkspaceID, let chID = state.selectedChannelID {
            await backfillChannel(workspaceID: wsID, channelID: chID, isInitial: true)
            if state.selectedWorkspace?.isRevoked != true {
                ensureRoomSocketRunning(for: CollabChannelKey(workspaceID: wsID, channelID: chID))
            }
        }
        return true
    }

    /// Resolves the Section 9 `(projectID, threadID)` pair for `(workspaceID, channelID)` if the channel is project-backed.
    internal func section9Route(workspaceID: String, channelID: String, threadID explicitThreadID: String?) -> (projectID: String, threadID: String)? {
        guard let channel = (state.channelsByWorkspace[workspaceID] ?? []).first(where: { $0.id == channelID }),
              let projectID = channel.projectID, !projectID.isEmpty,
              let threadID = explicitThreadID ?? state.selectedThreadID ?? channel.threads.first?.id,
              !threadID.isEmpty else {
            return nil
        }
        return (projectID, threadID)
    }

    /// Backfills events for one explicit Section 9 linked remote workspace on a project thread (`contract.md` §9).
    public func backfillProjectThread(
        projectID: String,
        channelID: String,
        threadID: String,
        workspaceID: String,
        after explicitCursor: Int64? = nil,
        limit: Int = 100
    ) async throws -> CollabEventsPage {
        guard state.isEnabled else { throw CollabError.featureDisabled }
        let key = CollabChannelKey(workspaceID: workspaceID, channelID: channelID)
        let cursor = explicitCursor ?? (state.cursorByChannel[key] ?? 0)
        let page = try await client.backfillProjectThreadEvents(
            projectID: projectID,
            channelID: channelID,
            threadID: threadID,
            workspaceID: workspaceID,
            localWorkspaceIDs: Set(state.privateLocalWorkspaces.map(\.id)),
            after: cursor,
            limit: limit
        )
        var next = state
        reducer.mergeEvents(page.events, key: key, hasMore: page.hasMore, isInitialBackfill: cursor == 0, state: &next)
        next.cursorByChannel[key] = max(next.cursorByChannel[key] ?? 0, page.nextAfter)
        replaceState(next)
        return page
    }

    /// Appends a durable event to one explicit Section 9 linked remote workspace on a project thread (`contract.md` §9).
    @discardableResult
    public func appendProjectThreadEvent(
        projectID: String,
        channelID: String,
        threadID: String,
        workspaceID: String,
        body: CollabChannelEvent.Body,
        idempotencyKey: String = UUID().uuidString
    ) async throws -> CollabChannelEvent {
        guard state.isEnabled else { throw CollabError.featureDisabled }
        let canonical = try await client.appendProjectThreadEvent(
            projectID: projectID,
            channelID: channelID,
            threadID: threadID,
            workspaceID: workspaceID,
            localWorkspaceIDs: Set(state.privateLocalWorkspaces.map(\.id)),
            idempotencyKey: idempotencyKey,
            body: body
        )
        let key = CollabChannelKey(workspaceID: workspaceID, channelID: channelID)
        var next = state
        reducer.mergeEvents([canonical], key: key, state: &next)
        replaceState(next)
        return canonical
    }
}
