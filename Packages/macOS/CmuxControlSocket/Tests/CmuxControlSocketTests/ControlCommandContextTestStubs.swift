import Foundation
import CmuxSettings
@testable import CmuxControlSocket
// Benign default implementations of the non-window domain seams, so a test fake
// that conforms to the full `ControlCommandContext` umbrella only has to
// implement the domain it actually exercises. Each domain's own tests override
// the methods they drive; everything else returns an inert "nothing here"
// result. As domains land, add their defaults here (one block per domain).
extension ControlCommandContext {
    /// Test default for the worker-lane resolution hop primitive: run the
    /// body on the main actor (inline when the test is already there, else a
    /// synchronous dispatch), mirroring the app's `v2MainSync` semantics.
    /// Test fakes have no app topology, so there is no known-ref refresh —
    /// exactly like the pre-migration main-lane coordinator tests, whose
    /// refresh also lived app-side.
    nonisolated func controlResolveOnMain<T: Sendable>(
        _ body: @MainActor (any ControlCommandContext) -> T
    ) -> T {
        // The hop is synchronous: the calling thread blocks until `body`
        // returns, so handing the seam into the main-actor window cannot
        // outlive the call (the same contract as the app's `v2MainSync`).
        // Strict checking can't see that, hence the unsafe transfer.
        nonisolated(unsafe) let seam: any ControlCommandContext = self
        if Thread.isMainThread {
            return MainActor.assumeIsolated { body(seam) }
        }
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated { body(seam) }
        }
    }
}
extension ControlAppFocusContext {
    func controlSetAppFocusOverride(_ focused: Bool?) {}
    func controlSimulateAppActive() {}
}

extension ControlFeedContext {
    nonisolated func controlFeedInvalidJumpMessage() -> String {
        "feed.jump requires workstream_id"
    }

    nonisolated func controlFeedResolvePossibleSurfaceAsync(
        workstreamID: String
    ) async -> Bool { false }
    nonisolated func controlFeedResolvePossibleSurface(
        workstreamID: String
    ) -> Bool { false }
    @MainActor
    func controlFeedSnapshotItems(pendingOnly: Bool) -> [JSONValue] { [] }
}

extension ControlPaneContext {
    func controlPaneList(routing: ControlRoutingSelectors) -> ControlPaneListSnapshot? { nil }
    func controlPaneRoutingResolvesTabManager(routing: ControlRoutingSelectors) -> Bool { false }
    func controlPaneResizeInvalidParametersMessage() -> String { "Invalid pane resize parameters" }
    func controlPaneSurfaceNotFoundMessage() -> String { "Surface not found" }
    func controlPaneFocus(
        routing: ControlRoutingSelectors,
        paneID: UUID
    ) -> ControlPaneFocusResolution { .tabManagerUnavailable }
    func controlPaneSurfaces(
        routing: ControlRoutingSelectors,
        paneID: UUID?
    ) -> ControlPaneSurfacesSnapshot? { nil }
    func controlPaneCreate(
        routing: ControlRoutingSelectors,
        inputs: ControlPaneCreateInputs
    ) -> ControlPaneCreateResolution { .tabManagerUnavailable }
    func controlPaneResize(
        routing: ControlRoutingSelectors,
        inputs: ControlPaneResizeInputs
    ) -> ControlPaneResizeResolution { .tabManagerUnavailable }
    func controlPaneSwap(
        sourcePaneID: UUID,
        targetPaneID: UUID,
        requestedFocus: Bool
    ) -> ControlPaneSwapResolution { .sourcePaneNotFound(sourcePaneID) }
    func controlPaneBreak(
        routing: ControlRoutingSelectors,
        paneID: UUID?,
        surfaceID: UUID?,
        requestedFocus: Bool
    ) -> ControlPaneBreakResolution { .tabManagerUnavailable }
    func controlPaneJoin(
        targetPaneID: UUID,
        surfaceID: UUID?,
        sourcePaneID: UUID?,
        hasFocusParam: Bool,
        focus: Bool
    ) -> ControlPaneJoinResolution { .missingSurface }
    func controlPaneLast(routing: ControlRoutingSelectors) -> ControlPaneLastResolution { .tabManagerUnavailable }
}

extension ControlCanvasContext {
    func controlCanvasInfo(routing: ControlRoutingSelectors) -> ControlCanvasInfoSnapshot? { nil }
    func controlCanvasSetMode(
        routing: ControlRoutingSelectors,
        mode: String
    ) -> ControlCanvasActionResolution { .tabManagerUnavailable }
    func controlCanvasSetFrame(
        routing: ControlRoutingSelectors,
        surfaceID: UUID,
        frame: ControlCanvasFrame
    ) -> ControlCanvasActionResolution { .tabManagerUnavailable }
    func controlCanvasAlign(
        routing: ControlRoutingSelectors,
        command: ControlCanvasAlignCommand
    ) -> ControlCanvasActionResolution { .tabManagerUnavailable }
    func controlCanvasReveal(
        routing: ControlRoutingSelectors,
        surfaceID: UUID?
    ) -> ControlCanvasActionResolution { .tabManagerUnavailable }
    func controlCanvasToggleOverview(
        routing: ControlRoutingSelectors
    ) -> ControlCanvasActionResolution { .tabManagerUnavailable }
    func controlCanvasZoom(
        routing: ControlRoutingSelectors,
        direction: ControlCanvasZoomDirection
    ) -> ControlCanvasActionResolution { .tabManagerUnavailable }
    func controlCanvasJoin(
        routing: ControlRoutingSelectors,
        surfaceID: UUID,
        targetSurfaceID: UUID
    ) -> ControlCanvasActionResolution { .tabManagerUnavailable }
    func controlCanvasBreak(
        routing: ControlRoutingSelectors,
        surfaceID: UUID
    ) -> ControlCanvasActionResolution { .tabManagerUnavailable }
    func controlCanvasSelectTab(
        routing: ControlRoutingSelectors,
        surfaceID: UUID
    ) -> ControlCanvasActionResolution { .tabManagerUnavailable }
    func controlCanvasSetViewport(
        routing: ControlRoutingSelectors,
        centerX: Double,
        centerY: Double,
        magnification: Double?
    ) -> ControlCanvasActionResolution { .tabManagerUnavailable }
    func controlCanvasNewPane(
        routing: ControlRoutingSelectors,
        type: String
    ) -> ControlCanvasActionResolution { .tabManagerUnavailable }
}

extension ControlNotificationContext {
    func controlNotificationCreate(
        routing: ControlRoutingSelectors,
        explicitSurfaceID: UUID?,
        title: String,
        subtitle: String,
        body: String,
        replyShapeWire: String?,
        effects: ControlNotificationEffectsPatch?
    ) -> ControlNotificationCreateResolution { .tabManagerUnavailable }

    func controlNotificationCreateForSurface(
        routing: ControlRoutingSelectors,
        surfaceID: UUID,
        title: String,
        subtitle: String,
        body: String,
        replyShapeWire: String?,
        effects: ControlNotificationEffectsPatch?
    ) -> ControlNotificationTargetedDeliveryResolution { .tabManagerUnavailable }

    func controlNotificationCreateForTarget(
        routing: ControlRoutingSelectors,
        workspaceID: UUID,
        surfaceID: UUID,
        title: String,
        subtitle: String,
        body: String,
        replyShapeWire: String?,
        effects: ControlNotificationEffectsPatch?
    ) -> ControlNotificationTargetedDeliveryResolution { .tabManagerUnavailable }

    func controlNotificationList() -> [ControlNotificationSnapshot] { [] }
    func controlNotificationDismissAllRead() -> Int { 0 }
    func controlNotificationDismiss(id: UUID) -> ControlNotificationDismissResolution { .notFound }
    func controlNotificationMarkRead(id: UUID) -> ControlNotificationMarkReadResolution { .notFound }
    func controlNotificationMarkRead(
        workspaceID: UUID,
        surfaceID: UUID?,
        hasSurfaceSelector: Bool
    ) -> Int { 0 }
    func controlNotificationMarkReadAll() -> Int { 0 }
    func controlNotificationOpen(id: UUID) -> ControlNotificationOpenResolution { .notificationNotFound }
    func controlNotificationJumpToUnread() -> ControlNotificationSnapshot? { nil }
    func controlNotificationClear() {}
    func controlNotificationClear(
        routing: ControlRoutingSelectors,
        workspaceID: UUID,
        surfaceID: UUID?
    ) -> ControlNotificationClearResolution {
        .cleared(workspaceID: workspaceID, surfaceID: surfaceID)
    }
    func controlNotificationClearForCaller(
        preferredWorkspaceID: UUID?,
        preferredSurfaceID: UUID?,
        callerTTY: String?,
        preferTTY: Bool
    ) -> ControlNotificationClearResolution {
        guard let preferredWorkspaceID else {
            return .workspaceNotFound(workspaceID: nil)
        }
        return .cleared(workspaceID: preferredWorkspaceID, surfaceID: preferredSurfaceID)
    }

    var notificationStrings: ControlNotificationStrings {
        ControlNotificationStrings(
            dismissSelectorRequired: "",
            idRequired: "",
            notFound: "",
            markReadSelectorRequired: "",
            surfaceIDInvalid: "",
            surfaceIDRequiresWorkspace: "",
            targetNotFound: "",
            clearCallerInvalid: "Missing or invalid caller",
            clearCallerSelectorsRequireCaller: "caller-only selectors require caller=true",
            clearCallerScopeConflict: "",
            clearPreferredWorkspaceIDInvalid: "",
            clearPreferredSurfaceIDInvalid: "",
            clearSurfaceIDRequiresWorkspace: "",
            clearWorkspaceIDInvalid: "",
            workspaceNotFound: "Workspace not found",
            surfaceNotFound: "Surface not found",
            clearUnavailable: "Notifications are unavailable. Try again."
        )
    }
}

extension ControlWorkspaceGroupContext {
    func controlWorkspaceGroupStrings() -> ControlWorkspaceGroupStrings {
        ControlWorkspaceGroupStrings(
            allChildrenAreAnchors: "",
            workspaceIsOtherGroupAnchor: "",
            invalidReferenceWorkspace: "invalid reference workspace",
            closeWorkspacesMustBeBoolean: "close workspaces must be boolean",
            emptyPinnedCannotUngroup: "empty pinned group cannot be ungrouped"
        )
    }

    func controlWorkspaceGroupList(
        routing: ControlRoutingSelectors
    ) -> ControlWorkspaceGroupListResolution { .tabManagerUnavailable }

    func controlCreateWorkspaceGroup(
        routing: ControlRoutingSelectors,
        name: String,
        cwd: String?,
        childWorkspaceIDs: [UUID],
        externalID: String?
    ) -> ControlWorkspaceGroupCreateResolution { .tabManagerUnavailable }

    func controlUngroupWorkspaceGroup(
        routing: ControlRoutingSelectors,
        groupID: UUID,
        removeGeneratedAnchor: Bool
    ) -> ControlWorkspaceGroupUngroupResolution { .tabManagerUnavailable }
    func controlDeleteWorkspaceGroup(routing: ControlRoutingSelectors, groupID: UUID) -> Int? { nil }
    func controlRenameWorkspaceGroup(routing: ControlRoutingSelectors, groupID: UUID, name: String) -> Bool? { nil }
    func controlSetWorkspaceGroupCollapsed(routing: ControlRoutingSelectors, groupID: UUID, isCollapsed: Bool) -> Bool? { nil }
    func controlSetWorkspaceGroupPinned(routing: ControlRoutingSelectors, groupID: UUID, isPinned: Bool) -> ControlWorkspaceGroupPinResolution { .tabManagerUnavailable }

    func controlAddWorkspaceToGroup(routing: ControlRoutingSelectors, groupID: UUID, workspaceID: UUID, placement: WorkspaceGroupNewPlacement?, referenceWorkspaceID: UUID?) -> ControlWorkspaceGroupAddResolution { .tabManagerUnavailable }

    func controlRemoveWorkspaceFromGroup(routing: ControlRoutingSelectors, workspaceID: UUID) -> Bool? { nil }
    func controlSetWorkspaceGroupAnchor(routing: ControlRoutingSelectors, groupID: UUID, workspaceID: UUID) -> Bool? { nil }

    func controlCreateWorkspaceInGroup(
        routing: ControlRoutingSelectors,
        groupID: UUID,
        placementRaw: String?
    ) -> ControlWorkspaceGroupNewWorkspaceResolution { .tabManagerUnavailable }

    func controlSetWorkspaceGroupColor(routing: ControlRoutingSelectors, groupID: UUID, hex: String?) -> Bool? { nil }
    func controlSetWorkspaceGroupIcon(routing: ControlRoutingSelectors, groupID: UUID, symbol: String?) -> (found: Bool, storedSymbol: String?)? { nil }

    func controlMoveWorkspaceGroup(
        routing: ControlRoutingSelectors,
        groupID: UUID,
        toIndex: Int?,
        beforeGroupID: UUID?,
        afterGroupID: UUID?
    ) -> Bool? { nil }

    func controlFocusWorkspaceGroup(
        routing: ControlRoutingSelectors,
        groupID: UUID
    ) -> ControlWorkspaceGroupFocusResolution { .tabManagerUnavailable }
}

extension ControlWorkspaceContext {
    func controlWorkspaceStrings() -> ControlWorkspaceStrings {
        ControlWorkspaceStrings(
            closeProtected: "", closeFailed: "",
            closeConfirmationRequired: "",
            reorderManyMissingOrder: "",
            reorderManyDuplicateWorkspace: "",
            workspaceNotFound: "",
            invalidWorkspaceRef: "",
            reorderIndexNotAnInteger: "",
            reorderMissingWorkspaceID: "",
            reorderTargetRequired: "",
            reorderManyTabManagerUnavailable: "", relayOwnerUnavailable: ""
        )
    }

    func controlWorkspaceRoutingResolvesTabManager(routing: ControlRoutingSelectors) -> Bool { false }

    func controlWorkspaceList(routing: ControlRoutingSelectors) -> ControlWorkspaceListResolution {
        .tabManagerUnavailable
    }

    func controlWorkspaceCurrent(routing: ControlRoutingSelectors) -> ControlWorkspaceCurrentResolution {
        .tabManagerUnavailable
    }

    func controlWorkspaceCreate(params: [String: JSONValue]) -> ControlCallResult {
        .err(code: "unavailable", message: "", data: nil)
    }

    func controlSelectWorkspace(
        routing: ControlRoutingSelectors,
        workspaceID: UUID
    ) -> ControlWorkspaceRoutedResolution { .tabManagerUnavailable }

    func controlCloseWorkspace(
        routing: ControlRoutingSelectors,
        workspaceID: UUID,
        force: Bool
    ) -> ControlWorkspaceCloseResolution { .tabManagerUnavailable }

    func controlMoveWorkspaceToWindow(
        workspaceID: UUID,
        windowID: UUID,
        focusRequested: Bool
    ) -> ControlWorkspaceMoveToWindowResolution { .workspaceNotFound }

    func controlReorderWorkspace(
        routing: ControlRoutingSelectors,
        workspaceID: UUID,
        toIndex: Int?,
        beforeWorkspaceID: UUID?,
        afterWorkspaceID: UUID?,
        dryRun: Bool
    ) -> ControlWorkspaceReorderResolution { .notFound }

    func controlReorderWorkspacesMany(
        routing: ControlRoutingSelectors,
        workspaceIDs: [UUID],
        dryRun: Bool
    ) -> ControlWorkspaceReorderManyResolution { .tabManagerUnavailable }

    func controlSubmitWorkspacePrompt(
        routing: ControlRoutingSelectors,
        workspaceID: UUID,
        message: String?
    ) -> ControlWorkspacePromptSubmitResolution { .tabManagerUnavailable }

    func controlRenameWorkspace(
        routing: ControlRoutingSelectors,
        workspaceID: UUID,
        title: String
    ) -> ControlWorkspaceRoutedResolution { .tabManagerUnavailable }

    func controlSelectNextWorkspace(routing: ControlRoutingSelectors) -> ControlWorkspaceNavigationResolution {
        .tabManagerUnavailable
    }

    func controlSelectPreviousWorkspace(routing: ControlRoutingSelectors) -> ControlWorkspaceNavigationResolution {
        .tabManagerUnavailable
    }

    func controlSelectLastWorkspace(routing: ControlRoutingSelectors) -> ControlWorkspaceNavigationResolution {
        .tabManagerUnavailable
    }

    func controlNavigateFocusHistory(
        forward: Bool,
        routing: ControlRoutingSelectors
    ) -> ControlWorkspaceNavigationResolution {
        .tabManagerUnavailable
    }

    func controlEqualizeWorkspaceSplits(
        routing: ControlRoutingSelectors,
        orientationFilter: String?
    ) -> ControlWorkspaceEqualizeResolution { .tabManagerUnavailable }

    func controlConfigureWorkspaceRemote(
        params: [String: JSONValue],
        workspaceID: UUID
    ) -> ControlCallResult { .err(code: "unavailable", message: "", data: nil) }

    func controlDisconnectWorkspaceRemote(
        workspaceID: UUID,
        clearConfiguration: Bool
    ) -> ControlWorkspaceRemoteResolution { .notFound(workspaceID: workspaceID) }

    func controlReconnectWorkspaceRemote(
        workspaceID: UUID,
        surfaceID: UUID?
    ) -> ControlWorkspaceRemoteResolution {
        .notFound(workspaceID: workspaceID)
    }

    func controlWorkspaceRemoteForegroundAuthReady(
        workspaceID: UUID,
        foregroundAuthToken: String?,
        resolvedControlPath: String?
    ) -> ControlWorkspaceRemoteResolution { .notFound(workspaceID: workspaceID) }

    func controlWorkspaceRemoteStatus(workspaceID: UUID) -> ControlWorkspaceRemoteResolution {
        .notFound(workspaceID: workspaceID)
    }

    func controlResolveRemoteWorkspaceID(
        routing: ControlRoutingSelectors,
        requestedWorkspaceID: UUID?
    ) -> UUID? { requestedWorkspaceID }

    func controlWorkspaceRemotePTYAttachEnd(
        workspaceID: UUID,
        surfaceID: UUID,
        sessionID: String
    ) -> ControlWorkspaceRemotePTYAttachEndResolution { .notFound }

    nonisolated func controlCurrentRemotePTYLifecycleOwner(
        sessionID: String,
        lifecycleID: String
    ) -> ControlRemotePTYLifecycleOwner? { nil }

    func controlWorkspaceRemoteTerminalSessionLaunching(
        workspaceID: UUID,
        surfaceID: UUID,
        terminalLifecycleID: UUID,
        attemptID: UUID
    ) -> ControlWorkspaceRemoteTerminalSessionConnectedResolution { .notFound }

    func controlWorkspaceRemoteTerminalSessionConnected(
        workspaceID: UUID,
        surfaceID: UUID,
        authority: ControlWorkspaceRemoteTerminalAuthority,
        attemptID: UUID,
        commitLease: (any ControlRemotePTYLifecycleCommitLease)?
    ) -> ControlWorkspaceRemoteTerminalSessionConnectedResolution { .notFound }

    func controlWorkspaceRemoteTerminalSessionEnd(
        workspaceID: UUID,
        surfaceID: UUID,
        relayPort: Int?,
        terminalLifecycleID: UUID?,
        sessionID: String?,
        lifecycleID: String?,
        lifecycleOnly: Bool
    ) -> ControlWorkspaceRemoteTerminalSessionEndResolution { .notFound }
}

extension ControlSurfaceContext {
    func controlSurfaceRoutingResolvesTabManager(routing: ControlRoutingSelectors) -> Bool { false }

    func controlSurfaceList(routing: ControlRoutingSelectors) -> ControlSurfaceListSnapshot? { nil }
    func controlSurfaceCurrent(routing: ControlRoutingSelectors) -> ControlSurfaceCurrentSnapshot? { nil }
    func controlSurfaceHealth(routing: ControlRoutingSelectors) -> ControlSurfaceHealthSnapshot? { nil }

    func controlSurfaceFocus(
        routing: ControlRoutingSelectors,
        surfaceID: UUID
    ) -> ControlSurfaceFocusResolution { .tabManagerUnavailable }

    func controlSurfaceRespawnStrings() -> ControlSurfaceRespawnStrings {
        ControlSurfaceRespawnStrings(
            invalidFocus: "",
            failed: "",
            surfaceNotFoundForID: "",
            tabManagerUnavailable: "",
            workspaceNotFound: "",
            noFocusedSurface: "",
            surfaceNotTerminal: ""
        )
    }
    func controlSurfaceNotFoundMessage() -> String { "Surface not found" }

    func controlSurfaceSplit(
        routing: ControlRoutingSelectors,
        inputs: ControlSurfaceSplitInputs
    ) -> ControlSurfaceSplitResolution { .tabManagerUnavailable }

    func controlSurfaceRespawn(
        routing: ControlRoutingSelectors,
        inputs: ControlSurfaceRespawnInputs
    ) -> ControlSurfaceRespawnResolution { .tabManagerUnavailable }

    func controlSurfaceCreate(
        routing: ControlRoutingSelectors,
        inputs: ControlSurfaceCreateInputs
    ) -> ControlSurfaceCreateResolution { .tabManagerUnavailable }

    func controlSurfaceClose(
        routing: ControlRoutingSelectors,
        surfaceID: UUID?,
        hasSurfaceIDParam: Bool,
        force: Bool
    ) -> ControlSurfaceCloseResolution { .tabManagerUnavailable }

    func controlSurfaceMove(params: [String: JSONValue]) -> ControlCallResult {
        .err(code: "internal_error", message: "", data: nil)
    }

    func controlSurfaceReorder(
        surfaceID: UUID,
        inputs: ControlSurfaceReorderInputs,
        requestedFocus: Bool
    ) -> ControlSurfaceReorderResolution { .surfaceNotFound(surfaceID) }

    func controlSurfaceRefresh(
        routing: ControlRoutingSelectors
    ) -> ControlSurfaceRefreshResolution { .tabManagerUnavailable }

    func controlSurfaceClearHistory(
        routing: ControlRoutingSelectors,
        surfaceID: UUID?,
        hasSurfaceIDParam: Bool
    ) -> ControlSurfaceClearHistoryResolution { .tabManagerUnavailable }

    func controlSurfaceTriggerFlash(
        routing: ControlRoutingSelectors,
        surfaceID: UUID?
    ) -> ControlSurfaceTriggerFlashResolution { .tabManagerUnavailable }

    nonisolated func controlSurfaceInputStrings() -> ControlSurfaceInputStrings {
        ControlSurfaceInputStrings(
            initialInputRequiresTerminalType: "",
            inputQueueFull: "",
            surfaceUnavailable: "",
            processExited: ""
        )
    }

    func controlSurfaceResumeStrings() -> ControlSurfaceResumeStrings {
        ControlSurfaceResumeStrings(
            agentSessionEndedMustBeBoolean: "",
            launchCommandMustBeValid: "",
            restoreClaimMustBeValid: ""
        )
    }

    func controlSurfaceSendText(
        routing: ControlRoutingSelectors,
        surfaceID: UUID?,
        hasSurfaceIDParam: Bool,
        text: String
    ) -> ControlSurfaceSendResolution { .tabManagerUnavailable }

    func controlSurfaceSendKey(
        routing: ControlRoutingSelectors,
        surfaceID: UUID?,
        hasSurfaceIDParam: Bool,
        key: String
    ) -> ControlSurfaceSendResolution { .tabManagerUnavailable }

    func controlSurfaceResumeSet(
        routing: ControlRoutingSelectors,
        explicitTargetID: UUID?,
        hasResolvedWindowID: Bool,
        inputs: ControlSurfaceResumeSetInputs
    ) -> ControlSurfaceResumeResolution { .surfaceNotFound }

    func controlSurfaceResumeGet(
        routing: ControlRoutingSelectors,
        explicitTargetID: UUID?,
        hasResolvedWindowID: Bool,
        claimCheckpointID: String?,
        claimSource: String?,
        claimUpdatedAt: Double?
    ) -> ControlSurfaceResumeResolution { .surfaceNotFound }

    func controlSurfaceResumeClear(
        routing: ControlRoutingSelectors,
        explicitTargetID: UUID?,
        hasResolvedWindowID: Bool,
        expectedCheckpointID: String?,
        expectedSource: String?,
        expectedUpdatedAt: Double?,
        agentSessionEnded: Bool
    ) -> ControlSurfaceResumeResolution { .surfaceNotFound }

    nonisolated func controlSurfaceParseShellActivityState(_ rawState: String) -> String? { nil }
    nonisolated func controlSurfaceParsePortScanKickReason(_ rawReason: String) -> String? { nil }

    func controlSurfaceReportTTY(
        workspaceID: UUID,
        requestedSurfaceID: UUID?,
        ttyName: String,
        authenticatedRemoteWorkspaceID: UUID?,
        terminalLifecycleID: UUID?,
        attemptID: UUID?
    )
        -> ControlSurfaceReportTTYResolution { .workspaceNotFound }
    func controlSurfaceReportPWD(workspaceID: UUID, requestedSurfaceID: UUID?, path: String)
        -> ControlSurfaceReportPWDResolution { .workspaceNotFound }
    func controlSurfaceReportGitBranch(
        workspaceID: UUID,
        requestedSurfaceID: UUID?,
        branch: String,
        isDirty: Bool?
    ) -> ControlSurfaceReportGitBranchResolution { .workspaceNotFound }
    func controlSurfaceClearGitBranch(workspaceID: UUID, requestedSurfaceID: UUID?)
        -> ControlSurfaceReportGitBranchResolution { .workspaceNotFound }

    func controlSurfaceReportShellState(
        workspaceID: UUID,
        requestedSurfaceID: UUID?,
        terminalLifecycleID: UUID?,
        stateRawValue: String,
        remoteRelayOwnerWorkspaceID: UUID?,
        remoteRelayConnectionID: UUID?
    ) -> ControlSurfaceReportShellStateResolution { .pending }

    func controlSurfaceInvalidTerminalLifecycleIDError() -> String {
        "Terminal session is out of date; restart the shell and try again"
    }

    func controlSurfacePortsKick(
        workspaceID: UUID,
        requestedSurfaceID: UUID?,
        reasonRawValue: String
    ) -> ControlSurfacePortsKickResolution { .workspaceNotFound }

    func controlDebugTerminals() -> JSONValue? { nil }
}

extension ControlMobileHostContext {
    private var mobileHostStubResult: ControlCallResult {
        .err(code: "unavailable", message: "", data: nil)
    }

    func controlMobileHostStatus(params: [String: JSONValue]) -> ControlCallResult { mobileHostStubResult }
    func controlMobileWorkspaceList(params: [String: JSONValue]) -> ControlCallResult { mobileHostStubResult }
    func controlMobileTerminalCreate(params: [String: JSONValue]) -> ControlCallResult { mobileHostStubResult }
    func controlMobileTerminalInput(params: [String: JSONValue]) -> ControlCallResult { mobileHostStubResult }
    func controlMobileTerminalReplay(params: [String: JSONValue]) -> ControlCallResult { mobileHostStubResult }
    func controlMobileTerminalViewport(params: [String: JSONValue]) -> ControlCallResult { mobileHostStubResult }
    func controlMobileTerminalScroll(params: [String: JSONValue]) -> ControlCallResult { mobileHostStubResult }
    func controlMobileTerminalMouse(params: [String: JSONValue]) -> ControlCallResult { mobileHostStubResult }
    func controlMobileTerminalPaste(params: [String: JSONValue]) -> ControlCallResult { mobileHostStubResult }
    func controlMobileTaskAttachmentUpload(params: [String: JSONValue]) -> ControlCallResult { mobileHostStubResult }
    func controlMobileChatSessionsDump() -> ControlCallResult { mobileHostStubResult }
}
