import CMUXMobileCore
import CmuxMobilePairedMac
import CmuxMobileShell
import CmuxMobileShellModel
import CmuxMobileSupport
import Foundation

extension WorkspaceShellView {
    #if os(iOS)
    var submitTaskComposerFromShell: @MainActor (
        String,
        String?,
        MobileWorkspaceCreateSpec,
        @escaping @MainActor () -> Void
    ) async -> Result<Void, MobileWorkspaceMutationFailure> {
        let store = store
        return { macDeviceID, instanceTag, spec, composerWillStartCreate in
            pendingCompactCreateNavigationWorkspaceIDs = nil
            var existingWorkspaceIDs: Set<MobileWorkspacePreview.ID>?
            let result = await store.submitTaskComposer(
                macDeviceID: macDeviceID,
                instanceTag: instanceTag,
                spec: spec,
                willStartCreate: {
                    composerWillStartCreate()
                    guard usesCompactStack else { return }
                    let targetWorkspaceIDs = Set(store.workspaces.map(\.id))
                    existingWorkspaceIDs = targetWorkspaceIDs
                    pendingCompactCreateNavigationWorkspaceIDs = targetWorkspaceIDs
                }
            )
            if usesCompactStack, let existingWorkspaceIDs {
                settlePendingCompactCreateNavigation(
                    result: result,
                    existingWorkspaceIDs: existingWorkspaceIDs
                )
            } else {
                pendingCompactCreateNavigationWorkspaceIDs = nil
            }
            return result
        }
    }
    #endif

    /// Workspace action closures, always present for the real store. Row and
    /// detail affordances gate themselves on each workspace's owning-Mac
    /// capability snapshot, so a secondary Mac is not hidden behind the
    /// foreground Mac's advertised capabilities.
    var renameWorkspaceClosure: ((MobileWorkspacePreview.ID, String) -> Void)? {
        let store = store
        return { id, title in
            Task { @MainActor in
                let result = await store.renameWorkspace(id: id, title: title)
                handleWorkspaceActionResult(result, action: .renameWorkspace)
            }
        }
    }

    /// One shared action path for customization sheets opened from the sidebar
    /// row or workspace title. Only fields edited from the sheet's initial
    /// snapshot are applied, so a concurrent update to an untouched field is
    /// preserved. The Mac protocol applies one field per request, so this
    /// refreshes between requests and rebases the sheet after any partial success
    /// or conflict.
    var customizeWorkspaceClosure: WorkspaceCustomizationAction? {
        let store = store
        return { id, initialDraft, submittedDraft in
            guard !Task.isCancelled else { return .failure() }
            guard let workspace = store.workspaces.first(where: { $0.id == id }) else {
                return .failure(failure: WorkspaceCustomizationSaveFailure(
                    title: Self.workspaceActionFailureTitle(action: .updateWorkspaceDescription),
                    message: L10n.string(
                        "mobile.workspace.customize.workspaceUnavailable",
                        defaultValue: "This workspace is no longer available. Reopen the workspace list and try again."
                    )
                ))
            }
            let current = WorkspaceCustomizationDraft(workspace: workspace)
            var landedDraft = current
            var attemptedMutation = false

            @MainActor func refreshAfterAttemptIfNeeded() async {
                if attemptedMutation {
                    await store.refreshAfterWorkspaceMutation(id: id)
                    attemptedMutation = false
                }
            }

            @MainActor func failureResult(
                failure: WorkspaceCustomizationSaveFailure? = nil
            ) async -> WorkspaceCustomizationSaveResult {
                await refreshAfterAttemptIfNeeded()
                let refreshedDraft = store.workspaces
                    .first(where: { $0.id == id })
                    .map(WorkspaceCustomizationDraft.init(workspace:)) ?? landedDraft
                let displayDraft = submittedDraft.rebasingUntouchedFields(
                    from: refreshedDraft,
                    comparedTo: initialDraft
                )
                return .failure(
                    rebasedTo: refreshedDraft == initialDraft ? nil : refreshedDraft,
                    displaying: displayDraft == refreshedDraft ? nil : displayDraft,
                    failure: failure
                )
            }

            @MainActor func saveFailure(
                from result: Result<Void, MobileWorkspaceMutationFailure>,
                action: WorkspaceActionToastAction
            ) -> WorkspaceCustomizationSaveFailure? {
                guard case let .failure(failure) = result else { return nil }
                return WorkspaceCustomizationSaveFailure(
                    title: Self.workspaceActionFailureTitle(action: action),
                    message: Self.workspaceActionFailureReasonText(failure)
                )
            }

            @MainActor func latestDraftAfterRefreshing() async -> WorkspaceCustomizationDraft? {
                await refreshAfterAttemptIfNeeded()
                guard let workspace = store.workspaces.first(where: { $0.id == id }) else {
                    return nil
                }
                let draft = WorkspaceCustomizationDraft(workspace: workspace)
                landedDraft = draft
                return draft
            }

            @MainActor func unavailableFailure() async -> WorkspaceCustomizationSaveResult {
                await failureResult(failure: WorkspaceCustomizationSaveFailure(
                    title: Self.workspaceActionFailureTitle(action: .updateWorkspaceDescription),
                    message: L10n.string(
                        "mobile.workspace.customize.workspaceUnavailable",
                        defaultValue: "This workspace is no longer available. Reopen the workspace list and try again."
                    )
                ))
            }

            @MainActor func conflictFailure(
                action: WorkspaceActionToastAction,
                authoritativeDraft: WorkspaceCustomizationDraft
            ) -> WorkspaceCustomizationSaveResult {
                let rebasedDraft = landedDraft.rebasingUntouchedFields(
                    from: authoritativeDraft,
                    comparedTo: initialDraft
                )
                return .failure(
                    rebasedTo: rebasedDraft == initialDraft ? nil : rebasedDraft,
                    failure: WorkspaceCustomizationSaveFailure(
                        title: Self.workspaceActionFailureTitle(action: action),
                        message: L10n.string(
                            "mobile.workspace.customize.concurrentChange",
                            defaultValue: "This workspace changed on your Mac. Review the latest values and save again."
                        )
                    )
                )
            }

            @MainActor func mutationDecision<Value: Equatable>(
                field: KeyPath<WorkspaceCustomizationDraft, Value>,
                action: WorkspaceActionToastAction
            ) async -> (
                decision: WorkspaceCustomizationFieldMutationDecision,
                authoritativeDraft: WorkspaceCustomizationDraft?,
                failure: WorkspaceCustomizationSaveResult?
            ) {
                guard initialDraft[keyPath: field] != submittedDraft[keyPath: field] else {
                    return (.none, nil, nil)
                }
                guard let authoritativeDraft = await latestDraftAfterRefreshing() else {
                    return (.none, nil, await unavailableFailure())
                }
                let decision = initialDraft.mutationDecision(
                    submitted: submittedDraft,
                    authoritative: authoritativeDraft,
                    field: field
                )
                guard decision != .conflict else {
                    return (
                        .conflict,
                        authoritativeDraft,
                        conflictFailure(
                            action: action,
                            authoritativeDraft: authoritativeDraft
                        )
                    )
                }
                return (decision, authoritativeDraft, nil)
            }

            let nameDecision = await mutationDecision(
                field: \.name,
                action: .renameWorkspace
            )
            if let failure = nameDecision.failure { return failure }
            if nameDecision.decision == .apply {
                attemptedMutation = true
                let result = await store.renameWorkspace(
                    id: id,
                    title: submittedDraft.name,
                    refreshAfterMutation: false
                )
                guard case .success = result, !Task.isCancelled else {
                    return await failureResult(failure: saveFailure(
                        from: result,
                        action: .renameWorkspace
                    ))
                }
                landedDraft = WorkspaceCustomizationDraft(
                    name: submittedDraft.name,
                    customDescription: landedDraft.customDescription,
                    customDescriptionIsTruncated: landedDraft.customDescriptionIsTruncated,
                    customColorHex: landedDraft.customColorHex,
                    isPinned: landedDraft.isPinned
                )
            }

            let descriptionDecision = await mutationDecision(
                field: \.customDescription,
                action: .updateWorkspaceDescription
            )
            if let failure = descriptionDecision.failure { return failure }
            if descriptionDecision.decision == .apply {
                if descriptionDecision.authoritativeDraft?.customDescriptionIsTruncated == true {
                    return await failureResult(failure: WorkspaceCustomizationSaveFailure(
                        title: Self.workspaceActionFailureTitle(action: .updateWorkspaceDescription),
                        message: L10n.string(
                            "mobile.workspace.customize.description.truncated",
                            defaultValue: "This Mac description is longer than iPhone can edit. Change it on Mac to avoid losing text."
                        )
                    ))
                }
                attemptedMutation = true
                let result = await store.setWorkspaceDescription(
                    id: id,
                    submittedDraft.customDescription,
                    refreshAfterMutation: false
                )
                guard case .success = result, !Task.isCancelled else {
                    return await failureResult(failure: saveFailure(
                        from: result,
                        action: .updateWorkspaceDescription
                    ))
                }
                landedDraft = WorkspaceCustomizationDraft(
                    name: landedDraft.name,
                    customDescription: submittedDraft.customDescription,
                    customDescriptionIsTruncated: false,
                    customColorHex: landedDraft.customColorHex,
                    isPinned: landedDraft.isPinned
                )
            }

            let colorDecision = await mutationDecision(
                field: \.customColorHex,
                action: .updateWorkspaceColor
            )
            if let failure = colorDecision.failure { return failure }
            if colorDecision.decision == .apply {
                attemptedMutation = true
                let result = await store.setWorkspaceColor(
                    id: id,
                    submittedDraft.customColorHex,
                    refreshAfterMutation: false
                )
                guard case .success = result, !Task.isCancelled else {
                    return await failureResult(failure: saveFailure(
                        from: result,
                        action: .updateWorkspaceColor
                    ))
                }
                landedDraft = WorkspaceCustomizationDraft(
                    name: landedDraft.name,
                    customDescription: landedDraft.customDescription,
                    customDescriptionIsTruncated: landedDraft.customDescriptionIsTruncated,
                    customColorHex: submittedDraft.customColorHex,
                    isPinned: landedDraft.isPinned
                )
            }

            let pinAction: WorkspaceActionToastAction = submittedDraft.isPinned
                ? .pinWorkspace
                : .unpinWorkspace
            let pinDecision = await mutationDecision(
                field: \.isPinned,
                action: pinAction
            )
            if let failure = pinDecision.failure { return failure }
            if pinDecision.decision == .apply {
                attemptedMutation = true
                let result = await store.setWorkspacePinned(
                    id: id,
                    submittedDraft.isPinned,
                    refreshAfterMutation: false
                )
                guard case .success = result, !Task.isCancelled else {
                    return await failureResult(failure: saveFailure(
                        from: result,
                        action: pinAction
                    ))
                }
                landedDraft = WorkspaceCustomizationDraft(
                    name: landedDraft.name,
                    customDescription: landedDraft.customDescription,
                    customDescriptionIsTruncated: landedDraft.customDescriptionIsTruncated,
                    customColorHex: landedDraft.customColorHex,
                    isPinned: submittedDraft.isPinned
                )
            }
            await refreshAfterAttemptIfNeeded()
            return Task.isCancelled ? await failureResult() : .success
        }
    }

    var setWorkspacePinnedClosure: ((MobileWorkspacePreview.ID, Bool) -> Void)? {
        let store = store
        return { id, pinned in
            Task { @MainActor in
                let result = await store.setWorkspacePinned(id: id, pinned)
                handleWorkspaceActionResult(
                    result,
                    action: pinned ? .pinWorkspace : .unpinWorkspace
                )
            }
        }
    }

    var setWorkspaceUnreadClosure: ((MobileWorkspacePreview.ID, Bool) -> Void)? {
        let store = store
        return { id, unread in
            Task { @MainActor in
                let result = await store.setWorkspaceUnread(id: id, unread)
                handleWorkspaceActionResult(
                    result,
                    action: unread ? .markWorkspaceUnread : .markWorkspaceRead
                )
            }
        }
    }

    var closeWorkspaceClosure: ((MobileWorkspacePreview.ID) -> Void)? {
        let store = store
        return { id in
            Task { @MainActor in
                // SSH workspaces close on their own host (cmux-tui workspace,
                // tmux session, or plain shell), never through a Mac RPC.
                if let row = store.workspaces.first(where: { $0.id == id }),
                   let deviceID = row.macDeviceID,
                   store.sshHostID(computerDeviceID: deviceID) != nil {
                    if let scopedID = store.sshScopedWorkspaceID(id) {
                        await store.sshComputers.closeWorkspace(scopedID: scopedID)
                    }
                    return
                }
                let result = await store.closeWorkspace(id: id)
                handleWorkspaceActionResult(result, action: .closeWorkspace)
            }
        }
    }

    var moveWorkspaceClosure: ((
        _ id: MobileWorkspacePreview.ID,
        _ groupID: MobileWorkspaceGroupPreview.ID?,
        _ beforeWorkspaceID: MobileWorkspacePreview.ID?,
        _ movesGroup: Bool
    ) async -> Bool)? {
        let store = store
        return { id, groupID, beforeWorkspaceID, movesGroup in
            let result = await store.moveWorkspace(
                id: id,
                toGroup: groupID,
                before: beforeWorkspaceID,
                movesGroup: movesGroup
            )
            await MainActor.run {
                handleWorkspaceActionResult(result, action: .moveWorkspace)
            }
            if case .success = result {
                return true
            }
            return false
        }
    }

    var renameWorkspaceGroupClosure: ((MobileWorkspaceGroupPreview.ID, String) -> Void)? {
        let store = store
        return { id, title in
            Task { @MainActor in
                let result = await store.renameWorkspaceGroup(id: id, title: title)
                handleWorkspaceActionResult(result, action: .renameGroup)
            }
        }
    }

    var setWorkspaceGroupPinnedClosure: ((MobileWorkspaceGroupPreview.ID, Bool) -> Void)? {
        let store = store
        return { id, pinned in
            Task { @MainActor in
                let result = await store.setWorkspaceGroupPinned(id: id, pinned)
                handleWorkspaceActionResult(
                    result,
                    action: pinned ? .pinGroup : .unpinGroup
                )
            }
        }
    }

    var ungroupWorkspaceGroupClosure: ((MobileWorkspaceGroupPreview.ID) -> Void)? {
        let store = store
        return { id in
            Task { @MainActor in
                let result = await store.ungroupWorkspaceGroup(id: id)
                handleWorkspaceActionResult(result, action: .ungroupGroup)
            }
        }
    }

    var deleteWorkspaceGroupClosure: ((MobileWorkspaceGroupPreview.ID) -> Void)? {
        let store = store
        return { id in
            Task { @MainActor in
                let result = await store.deleteWorkspaceGroup(id: id)
                handleWorkspaceActionResult(result, action: .deleteGroup)
            }
        }
    }

    /// Group collapse/expand closure. Present when the Mac advertises
    /// `workspace.groups.v1` or has actually emitted group sections.
    var toggleGroupCollapsedClosure: ((MobileWorkspaceGroupPreview.ID, Bool) -> Void)? {
        guard store.supportsWorkspaceGroups || !store.workspaceGroups.isEmpty else { return nil }
        let store = store
        return { id, collapsed in Task { await store.setWorkspaceGroupCollapsed(id: id, collapsed) } }
    }

    var createWorkspaceInGroupInCompactStackClosure: ((MobileWorkspaceGroupPreview.ID) -> Void)? {
        guard store.supportsWorkspaceCreateInGroup, sshCreateHostID == nil else { return nil }
        return { groupID in createWorkspaceInCompactStack(inGroup: groupID) }
    }

    var createWorkspaceInGroupIfConnectedClosure: ((MobileWorkspaceGroupPreview.ID) -> Void)? {
        guard store.supportsWorkspaceCreateInGroup, sshCreateHostID == nil else { return nil }
        return { groupID in createWorkspaceIfConnected(inGroup: groupID) }
    }

    var createWorkspaceGroupInCompactStackClosure: (() -> Void)? {
        guard store.supportsWorkspaceGroupCreate, sshCreateHostID == nil else { return nil }
        return { createWorkspaceGroupIfConnected() }
    }

    var createWorkspaceGroupIfConnectedClosure: (() -> Void)? {
        guard store.supportsWorkspaceGroupCreate, sshCreateHostID == nil else { return nil }
        return { createWorkspaceGroupIfConnected() }
    }

    func createWorkspaceInCompactStack() {
        createWorkspaceInCompactStack(inGroup: nil)
    }

    func createWorkspaceInCompactStack(inGroup groupID: MobileWorkspaceGroupPreview.ID?) {
        guard canCreateWorkspaceForMacSelection else { return }
        noteWorkspaceCreationStarted()
        if let hostID = sshCreateHostID {
            createSSHWorkspace(hostID: hostID)
            return
        }
        let existingWorkspaceIDs = Set(store.workspaces.map(\.id))
        pendingCompactCreateNavigationWorkspaceIDs = existingWorkspaceIDs
        if store.usesLocalWorkspaceCreationFallback {
            store.createWorkspace(inGroup: groupID)
            settlePendingCompactCreateNavigation(
                result: .success(()),
                existingWorkspaceIDs: existingWorkspaceIDs
            )
            return
        }
        Task { @MainActor in
            let result = await store.createWorkspaceRequest(inGroup: groupID)
            if case .failure = result { noteWorkspaceCreationFailed() }
            handleWorkspaceActionResult(
                result,
                action: groupID == nil ? .createWorkspace : .createWorkspaceInGroup
            )
            settlePendingCompactCreateNavigation(
                result: result,
                existingWorkspaceIDs: existingWorkspaceIDs
            )
        }
    }

    func createWorkspaceIfConnected() {
        createWorkspaceIfConnected(inGroup: nil)
    }

    func createWorkspaceIfConnected(inGroup groupID: MobileWorkspaceGroupPreview.ID?) {
        guard canCreateWorkspaceForMacSelection else { return }
        noteWorkspaceCreationStarted()
        if let hostID = sshCreateHostID {
            createSSHWorkspace(hostID: hostID)
            return
        }
        if store.usesLocalWorkspaceCreationFallback {
            store.createWorkspace(inGroup: groupID)
            return
        }
        Task { @MainActor in
            let result = await store.createWorkspaceRequest(inGroup: groupID)
            if case .failure = result { noteWorkspaceCreationFailed() }
            handleWorkspaceActionResult(
                result,
                action: groupID == nil ? .createWorkspace : .createWorkspaceInGroup
            )
        }
    }

    /// New Workspace from a Cloud machine's workspace: made on that machine,
    /// then opened through the same navigation a Mac-side create takes.
    func createWorkspaceOnExternalHost(beside workspaceID: MobileWorkspacePreview.ID) {
        noteWorkspaceCreationStarted()
        runExternalHostWorkspaceCreate { store in
            await store.createExternalHostWorkspace(beside: workspaceID)
        }
    }

    /// New Workspace targeting a Cloud machine from the list's menu, or from
    /// a computers scope naming one.
    func createWorkspaceOnExternalHost(onHost hostID: String) {
        noteWorkspaceCreationStarted()
        runExternalHostWorkspaceCreate { store in
            await store.createExternalHostWorkspace(onHost: hostID)
        }
    }

    private func runExternalHostWorkspaceCreate(
        _ create: @escaping @MainActor (CMUXMobileShellStore) async -> Result<Void, MobileWorkspaceMutationFailure>
    ) {
        let existingWorkspaceIDs = Set(store.workspaces.map(\.id))
        let settlesCompactNavigation = usesCompactStack
        if settlesCompactNavigation {
            pendingCompactCreateNavigationWorkspaceIDs = existingWorkspaceIDs
        }
        Task { @MainActor in
            let result = await create(store)
            if case .failure = result { noteWorkspaceCreationFailed() }
            handleWorkspaceActionResult(result, action: .createWorkspace)
            if settlesCompactNavigation {
                settlePendingCompactCreateNavigation(
                    result: result,
                    existingWorkspaceIDs: existingWorkspaceIDs
                )
            }
        }
    }

    func createWorkspaceGroupIfConnected() {
        guard canCreateWorkspaceForMacSelection, sshCreateHostID == nil else { return }
        Task { @MainActor in
            let result = await store.createWorkspaceGroup()
            handleWorkspaceActionResult(result, action: .createWorkspaceGroup)
        }
    }

    /// New Workspace on an SSH computer (PRD D22, D31): a cmux-tui
    /// workspace, a tmux session, or a shell, then open it. Failures land on
    /// the computer's status (shown by the list's SSH banner), not a toast.
    ///
    /// `+` always names the kind. Entry points without a kind menu (the
    /// terminal's New Workspace button, a keyboard shortcut) repeat the
    /// kind of the workspace on screen when it is on this computer, else
    /// the first kind the computer can create (cmux-tui, tmux, shell).
    func createSSHWorkspace(hostID: UUID, kind: MobileSSHWorkspaceKind? = nil) {
        noteWorkspaceCreationStarted()
        let store = store
        let compact = usesCompactStack
        let resolved = kind ?? defaultSSHWorkspaceKind(hostID: hostID)
        Task { @MainActor in
            guard let id = await store.createSSHWorkspace(hostID: hostID, kind: resolved) else {
                noteWorkspaceCreationFailed()
                return
            }
            store.selectedWorkspaceID = id
            if compact {
                compactNavigationPath = [id]
            }
        }
    }

    private func defaultSSHWorkspaceKind(hostID: UUID) -> MobileSSHWorkspaceKind {
        if let selected = store.selectedWorkspaceID,
           let row = store.workspaces.first(where: { $0.id == selected }),
           row.macDeviceID == store.sshComputerDeviceID(hostID: hostID),
           let kind = store.sshWorkspaceKind(workspaceID: selected) {
            return kind
        }
        let available = store.sshComputers.kindAvailability(hostID: hostID)
        return available.first { $0.isAvailable && !$0.needsInstall }?.kind ?? .shell
    }

    /// The kinds `+` offers when it creates on one SSH computer; empty for
    /// a Mac.
    var sshNewWorkspaceKinds: [WorkspaceCreateKindOption] {
        guard let hostID = sshCreateHostID else { return [] }
        return store.sshComputers.kindAvailability(hostID: hostID).map(WorkspaceCreateKindOption.init)
    }

    #if os(iOS)
    /// Computers `+` offers while "All Computers" is shown: connected Macs,
    /// Cloud machines, and every saved SSH computer (creating on one connects
    /// it). Empty when the list is scoped to one computer.
    var newWorkspaceComputerTargets: [WorkspaceCreateComputerTarget] {
        switch macSelectionScope.visibleSelection {
        case .machine:
            return []
        case .all, .automatic:
            break
        }
        let buildScope = MobileIOSBuildScope.current()
        var targets: [WorkspaceCreateComputerTarget] = []
        for mac in store.displayPairedMacs where macAcceptsNewWorkspace(mac) {
            let name = buildScope.map { $0.computerDisplayName(mac.resolvedName) } ?? mac.resolvedName
            targets.append(WorkspaceCreateComputerTarget(
                id: mac.id,
                kind: .mac(macDeviceID: mac.macDeviceID, instanceTag: mac.instanceTag),
                name: name,
                statusText: nil,
                statusColor: MobileSSHHostStatus.connected.sshStatusColor
            ))
        }
        for host in store.sshComputers.hosts {
            let status = store.sshComputers.statusByHost[host.id] ?? .idle
            targets.append(WorkspaceCreateComputerTarget(
                id: store.sshComputerDeviceID(hostID: host.id),
                kind: .ssh(host.id),
                // No dev build tag suffix: an SSH host is not a cmux build.
                name: host.name,
                statusText: status == .connected ? nil : status.sshStatusText,
                statusColor: status.sshStatusColor,
                sshKinds: store.sshComputers.kindAvailability(hostID: host.id).map(WorkspaceCreateKindOption.init)
            ))
        }
        var cloudHosts = store.externalHostSummaries
        let knownCloudHostIDs = Set(cloudHosts.map(\.hostID))
        let cloudRowsByHost = Dictionary(
            grouping: store.workspaces.compactMap { workspace -> (String, MobileWorkspacePreview)? in
                guard let hostID = workspace.macDeviceID,
                      store.externalHostOwnsHost(hostID),
                      !store.externalHostIsHidden(hostID) else { return nil }
                return (hostID, workspace)
            },
            by: { $0.0 }
        )
        for (hostID, rows) in cloudRowsByHost where !knownCloudHostIDs.contains(hostID) {
            cloudHosts.append(MobileExternalHostSummary(
                hostID: hostID,
                displayName: rows.first?.1.macDisplayName,
                status: store.externalHostIsConnected(hostID) ? .connected : .unavailable,
                workspaceCount: rows.count,
                isHidden: false
            ))
        }
        for host in cloudHosts where !host.isHidden {
            targets.append(WorkspaceCreateComputerTarget(
                id: host.hostID,
                kind: .cloud(hostID: host.hostID),
                name: host.displayName ?? host.hostID,
                statusText: host.status == .connected ? nil : host.status.label,
                statusColor: host.status.tintColor
            ))
        }
        return targets
    }

    /// A paired Mac is offered when it is the live foreground connection or
    /// its own connection reports healthy.
    private func macAcceptsNewWorkspace(_ mac: MobilePairedMac) -> Bool {
        isForegroundMac(macDeviceID: mac.macDeviceID, instanceTag: mac.instanceTag)
            || store.macConnectionStatuses[mac.id] == .connected
    }

    private func isForegroundMac(macDeviceID: String, instanceTag: String?) -> Bool {
        store.connectionState == .connected
            && store.connectedMacDeviceID == macDeviceID
            && Self.sameInstanceTag(store.connectedMacInstanceTag, instanceTag)
    }

    private static func sameInstanceTag(_ lhs: String?, _ rhs: String?) -> Bool {
        func normalized(_ tag: String?) -> String? {
            guard let trimmed = tag?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            return trimmed
        }
        return normalized(lhs) == normalized(rhs)
    }

    /// Creates a workspace on the computer chosen from `+`'s menu. A Mac that
    /// is not the foreground connection becomes it first (the same switch the
    /// computers picker performs), then `create` runs the usual create path.
    func createWorkspace(
        on target: WorkspaceCreateComputerTarget,
        kind: MobileSSHWorkspaceKind?,
        create: @escaping () -> Void
    ) {
        switch target.kind {
        case .ssh(let hostID):
            createSSHWorkspace(hostID: hostID, kind: kind)
        case .cloud(let hostID):
            createWorkspaceOnExternalHost(onHost: hostID)
        case .mac(let macDeviceID, let instanceTag):
            if isForegroundMac(macDeviceID: macDeviceID, instanceTag: instanceTag) {
                create()
                return
            }
            Task { @MainActor in
                guard await switchMacFromWorkspacePicker(macDeviceID: macDeviceID, instanceTag: instanceTag) else { return }
                create()
            }
        }
    }
    #endif

    func settlePendingCompactCreateNavigation(
        result: Result<Void, MobileWorkspaceMutationFailure>,
        existingWorkspaceIDs: Set<MobileWorkspacePreview.ID>
    ) {
        let succeeded = if case .success = result { true } else { false }
        if let createdPath = compactNavigationPolicy.pathForCompletedCreate(
            currentPath: compactNavigationPath,
            selectedWorkspaceID: store.selectedWorkspaceID,
            existingWorkspaceIDs: existingWorkspaceIDs,
            succeeded: succeeded
        ) {
            pendingCompactCreateNavigationWorkspaceIDs = nil
            compactNavigationPath = createdPath
        } else {
            pendingCompactCreateNavigationWorkspaceIDs = nil
        }
    }
}
