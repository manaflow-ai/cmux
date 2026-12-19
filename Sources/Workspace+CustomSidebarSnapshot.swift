import CmuxAgentChat
import CmuxMobileHost
import CmuxSidebar
import Foundation

@MainActor
extension Workspace {
    /// Projects live workspace state into the custom-sidebar interpreter input snapshot.
    func customSidebarWorkspaceSnapshot(
        index: Int,
        selectedId: UUID?,
        unreadCount: Int,
        agentIndex: CustomSidebarAgentBindingIndex
    ) -> CustomSidebarWorkspaceSnapshot {
        let focusedPanelId = focusedPanelId
        let displayTitle = customTitle ?? title
        let surfaces = customSidebarSurfaceSnapshots(focusedPanelId: focusedPanelId)
        let firstBranch = sidebarGitBranchesInDisplayOrder().first
        let progress = self.progress.map {
            CustomSidebarWorkspaceSnapshot.Progress(value: $0.value, label: $0.label)
        }
        let remote = remoteDisplayTarget.map { target in
            CustomSidebarWorkspaceSnapshot.Remote(
                target: target,
                stateRawValue: remoteConnectionState.rawValue,
                isConnected: remoteConnectionState == .connected
            )
        }
        return CustomSidebarWorkspaceSnapshot(
            id: id,
            title: displayTitle,
            isSelected: id == selectedId,
            isPinned: isPinned,
            index: index,
            directory: presentedCurrentDirectory ?? "",
            listeningPorts: listeningPorts,
            unreadCount: unreadCount,
            surfaces: surfaces,
            surfaceCount: bonsplitController.allPaneIds.reduce(0) {
                $0 + bonsplitController.tabs(inPane: $1).count
            },
            customDescription: customDescription,
            customColor: customColor,
            gitBranch: firstBranch?.branch,
            gitIsDirty: firstBranch?.isDirty ?? false,
            pullRequestValues: customSidebarPullRequestValues(),
            progress: progress,
            latestConversationMessage: latestConversationMessage,
            latestSubmittedMessage: latestSubmittedMessage,
            latestSubmittedAt: latestSubmittedAt,
            remote: remote,
            agents: customSidebarAgentSnapshots(surfaces: surfaces, agentIndex: agentIndex),
            groupId: groupId,
            taskStatus: effectiveTaskStatus.rawValue,
            emoji: Self.customSidebarLeadingEmoji(in: displayTitle)
        )
    }

    /// Returns the first grapheme when a workspace display title starts with
    /// an emoji. The custom-sidebar context keeps the full title and exposes
    /// this optional projection so a sidebar can render the emoji separately.
    private static func customSidebarLeadingEmoji(in title: String) -> String? {
        guard let first = title.first,
              first.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation }) else {
            return nil
        }
        return String(first)
    }

    /// Surface bindings are authoritative across moves and relaunches.
    /// Only unbound sessions fall back to their stored workspace ID.
    private func customSidebarAgentSnapshots(
        surfaces: [CustomSidebarSurfaceSnapshot],
        agentIndex: CustomSidebarAgentBindingIndex
    ) -> [CustomSidebarAgentSnapshot] {
        agentIndex.bindings(workspaceId: id, panelIds: Set(surfaces.map(\.panelId))).map { record, panelId in
            let status: String
            let stateSince: Date?
            switch record.state {
            case .idle:
                status = "idle"
                stateSince = nil
            case .working(let since):
                status = "working"
                stateSince = since
            case .needsInput(let since):
                status = "needs_input"
                stateSince = since
            case .ended:
                status = "ended"
                stateSince = nil
            }
            return CustomSidebarAgentSnapshot(
                sessionId: record.sessionID,
                kind: record.agentKind.sourceName,
                name: record.agentKind.displayName,
                status: status,
                stateSince: stateSince,
                lastActivityAt: record.lastActivityAt,
                title: record.title,
                panelId: panelId,
                surfaceId: panelId.flatMap { customSidebarFocusSurfaceId(panelId: $0) },
                workingDirectory: record.workingDirectory,
                transcriptPath: record.transcriptPath,
                pid: record.pid,
                children: record.children.map { child in
                    CustomSidebarAgentChildSnapshot(
                        id: child.id,
                        label: child.label,
                        isRunning: child.isRunning,
                        startedAt: child.startedAt,
                        endedAt: child.endedAt
                    )
                }
            )
        }
    }

    /// The id `surface.focus` accepts for a tab's panel, shared by tab and
    /// agent snapshots. A mirror without a projection has no focus target.
    private func customSidebarFocusSurfaceId(panelId: UUID) -> UUID? {
        isRemoteTmuxControlContainer(panelId)
            ? activeRemoteTmuxControlSurfaceProjection(containerPanelID: panelId)?.surfaceID
            : panelId
    }

    private func customSidebarSurfaceSnapshots(focusedPanelId: UUID?) -> [CustomSidebarSurfaceSnapshot] {
        var surfaces: [CustomSidebarSurfaceSnapshot] = []
        for paneId in bonsplitController.allPaneIds {
            for tab in bonsplitController.tabs(inPane: paneId) {
                guard let panelId = panelIdFromSurfaceId(tab.id) else { continue }
                // Keep tab identity stable, but expose only IDs accepted by surface.*.
                let focusSurfaceId = customSidebarFocusSurfaceId(panelId: panelId)
                let git = reportedPanelGitBranch(panelId: panelId)
                let prompt = panelPrompts[panelId]
                surfaces.append(
                    CustomSidebarSurfaceSnapshot(
                        panelId: panelId,
                        surfaceId: focusSurfaceId,
                        title: resolvedPanelTitle(panelId: panelId, fallback: tab.title),
                        isFocused: panelId == focusedPanelId,
                        isPinned: pinnedPanelIds.contains(panelId),
                        directory: reportedPanelDirectory(panelId: panelId),
                        gitBranch: git?.branch,
                        gitIsDirty: git?.isDirty ?? false,
                        listeningPorts: surfaceListeningPorts[panelId] ?? [],
                        latestSubmittedMessage: prompt?.message,
                        latestSubmittedAt: prompt?.submittedAt,
                        hasUnreadNotification: hasUnreadNotification(panelId: panelId)
                    )
                )
            }
        }
        return surfaces
    }
}
