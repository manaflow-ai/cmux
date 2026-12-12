public import CMUXMobileCore
internal import CmuxMobileDiagnostics
public import CmuxMobilePairedMac
public import CmuxMobileRPC
public import CmuxMobileShellModel
public import CmuxMobileTransport
public import Foundation
internal import OSLog

private let mobileShellLog = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "dev.cmux.ios",
    category: "mobile-shell"
)

enum StoredMacReconnectOutcome: Equatable, Sendable {
    case connected
    case failed(DiagnosticFailureKind)
    case superseded

    var didConnect: Bool {
        if case .connected = self { return true }
        return false
    }
}

@MainActor
extension MobileShellComposite {
    func startObservingNetworkPathChanges() {
        guard !networkPathObservationStarted else { return }
        networkPathObservationStarted = true
        let reachability = self.reachability
        networkPathObservationTask = Task { @MainActor [weak self] in
            // Each yield marks a meaningful path change (offline->online or a
            // primary-interface switch while online); recover the live
            // connection so a moving network repaints instead of going stale.
            for await _ in reachability.pathChanges() {
                guard let self, !Task.isCancelled else { return }
                let isOnline = await reachability.isOnline
                self.diagnosticLog?.record(DiagnosticEvent(
                    .reachabilityChanged,
                    a: isOnline ? 1 : 0
                ))
                // Route strikes and hard gates accumulated on the old path
                // predict nothing about the new one; drop them before this
                // recovery pass so it is not refused by stale poisoning.
                await self.connectAttemptRegistry.resetRouteHealthForNetworkChange()
                guard !Task.isCancelled else { return }
                self.recoverMobileConnection(trigger: .networkChange)
            }
        }
    }

    /// Foreground, network, presence, liveness, and stream-failure recovery all
    /// enter the same owner. Foreground starts with a positive-liveness probe;
    /// a failed probe promotes that exact attempt to one stored-Mac redial.
    ///
    /// After a long background the session may be half-open: the Mac idled
    /// it out while the phone was suspended, but the phone's native
    /// connection has not observed the close yet. That probe shows
    /// Reconnecting after a short grace, and two unanswered probes redial
    /// instead of retaining a session that only looks open.
    func recoverForegroundConnectionIfNeeded(
        resyncAfterHealthy: Bool,
        afterLongBackground: Bool = false
    ) {
        guard connectionState == .connected,
              let client = remoteClient,
              pairedMacStore != nil else { return }
        guard foregroundRefreshIsActive else {
            pendingInactiveRecoveryTrigger = .foreground
            return
        }
        startConnectionRecovery(
            trigger: .foreground,
            expectedClient: client,
            probeCurrentConnection: true,
            resyncAfterHealthy: resyncAfterHealthy,
            preclaimedAttempt: nil,
            unansweredProbeIsDead: afterLongBackground
        )
    }

    /// Single guarded recovery entry for every trigger (network change, manual
    /// Retry). When still connected, a network move usually only broke the event
    /// stream while input keeps flowing over the surviving connection, so a
    /// resync re-subscribes and requests a render-grid replay to repaint.
    /// Otherwise the connection dropped, so reconnect once; on failure the UI
    /// shows Retry and the next network change re-attempts automatically.
    func recoverMobileConnection(trigger: RecoveryTrigger) {
        guard remoteClient != nil || pairedMacStore != nil else { return }
        // A dial launched while the scene is inactive suspends with the
        // process; park the trigger and replay it once on foreground.
        guard foregroundRefreshIsActive else {
            pendingInactiveRecoveryTrigger = trigger
            return
        }
        if workspaceListRecoveryActive,
           workspaceListRecoveryWaitingForConnectionAttempt,
           trigger != .manual {
            // A background recovery arriving before the Retry path claims the
            // shared owner belongs to a different lifecycle. Do not let the
            // old empty-state row cancel that newer attempt.
            workspaceListRecoveryWaitingForConnectionAttempt = false
            workspaceListRecoveryConnectionAttemptID = nil
        }
        // Launch and explicit stored-Mac restores claim their reconnect
        // generation before awaiting the transport. Starting a recovery owner
        // beside that operation would immediately start a nested restore,
        // advance the generation, and cancel the dial already in flight.
        // Automatic wake-ups are satisfied by the active restore. Manual retry
        // and connection-method changes remain explicit replacements.
        if isReconnectingStoredMac, !connectionRecoveryOwner.isActive {
            switch trigger {
            case .manual, .connectionMethodChanged:
                break
            case .networkChange, .presencePush, .directoryChanged, .foreground, .liveness,
                 .eventStreamEnded, .subscriptionStartFailed,
                 .transportWriteTimedOut, .automaticBackoffExpired:
                MobileDebugLog.anchormux(
                    "connection.recovery coalesced trigger=\(trigger.description) "
                        + "storedMacGeneration=\(storedMacReconnectGeneration)"
                )
                return
            }
        }
        if let accountID = identityProvider?.currentUserID {
            switch trigger {
            case .manual, .networkChange, .foreground, .connectionMethodChanged:
                clearTransientAutomaticReconnectBackoff(accountID: accountID)
            case .presencePush, .directoryChanged:
                guard !automaticIrohReconnectIsBlocked(accountID: accountID) else {
                    return
                }
            case .liveness, .eventStreamEnded, .subscriptionStartFailed,
                 .transportWriteTimedOut, .automaticBackoffExpired:
                break
            }
        }
        // Automatic wake-ups arriving BEFORE the first stored-Mac restore for
        // the current account/team scope are satisfied by that upcoming
        // restore, exactly like the wake-ups coalesced into an active restore
        // above. In that window auth bootstrap and paired-Mac hydration may
        // still be in flight (the launch directory stream emits its initial
        // snapshot within milliseconds of mount), so a recovery dial started
        // here runs against half-initialized state. Its predictable failure
        // arms the account cooldown, which then filters Iroh out of the real
        // startup restore and settles it as noRoute while the Mac is
        // reachable. Starting the first restore is owned by the app root's
        // startup coordinator (see `currentTeamDidChange`); the foreground
        // path already defers the same way in
        // `recoverDisconnectedOnForegroundIfNeeded`.
        if shouldDeferAutomaticRecoveryToFirstStoredMacRestore(trigger: trigger) {
            MobileDebugLog.anchormux(
                "connection.recovery deferred to first stored-Mac restore "
                    + "trigger=\(trigger.description)"
            )
            return
        }
        let connectionMethodChanged: Bool
        if case .connectionMethodChanged = trigger {
            connectionMethodChanged = true
            // A method change invalidates every route decision made by an
            // in-flight recovery. The replacement below owns a new generation
            // and is the only attempt allowed to publish a foreground client.
            connectionRecoveryOwner.cancel()
            if workspaceListRecoveryActive {
                workspaceListRecoveryConnectionAttemptID = nil
                workspaceListRecoveryWaitingForConnectionAttempt = false
            }
            applyConnectionRecoveryOwnerState()
            invalidateStoredMacReconnectAttempt()
        } else {
            connectionMethodChanged = false
        }
        beginConnectionRecovery(
            trigger: trigger,
            expectedClient: remoteClient,
            probeCurrentConnection: !connectionMethodChanged
                && connectionState == .connected
                && remoteClient != nil,
            resyncAfterHealthy: true
        )
        // A disconnected redial has cleared its foreground identity. Starting
        // aggregation then would classify that same stored Mac as secondary and
        // race the foreground attempt for one physical route lease.
        if multiMacAggregationEnabled,
           trigger.reschedulesSecondaryAggregation,
           connectionState == .connected,
           remoteClient != nil,
           !connectionRecoveryOwner.isRedialingOrValidating {
            scheduleSecondaryAggregation()
        }
    }

    /// Whether an automatic recovery trigger must defer to the first
    /// stored-Mac restore of the current account/team scope instead of
    /// dialing independently. Explicit user intent (manual retry, a
    /// connection-method change) never defers. Triggers carrying live
    /// connection evidence only reach this entry disconnected, where the
    /// upcoming restore satisfies them the same way.
    private func shouldDeferAutomaticRecoveryToFirstStoredMacRestore(
        trigger: RecoveryTrigger
    ) -> Bool {
        switch trigger {
        case .manual, .connectionMethodChanged:
            return false
        case .networkChange, .presencePush, .directoryChanged, .foreground,
             .liveness, .eventStreamEnded, .subscriptionStartFailed,
             .transportWriteTimedOut, .automaticBackoffExpired:
            break
        }
        return isSignedIn
            && pairedMacStore != nil
            && connectionState != .connected
            && !didFinishStoredMacReconnectAttempt
            && !didSettleExplicitForegroundConnect
            && !isReconnectingStoredMac
    }

    /// Checks native connection state before promoting a feature failure to
    /// recovery. An event stream can end while Iroh has already replaced the
    /// underlying path, so the stream ending alone does not justify retiring
    /// the RPC client. Transports without native observation retain their
    /// existing error-driven recovery; Iroh owns its own dead-peer detection.
    func recoverDeadConnection(
        trigger: RecoveryTrigger,
        expectedClient: MobileCoreRPCClient
    ) {
        guard remoteClient === expectedClient, connectionState == .connected else { return }
        Task { @MainActor [weak self] in
            let closed = await expectedClient.isTransportClosed()
            guard let self,
                  self.remoteClient === expectedClient,
                  self.connectionState == .connected else { return }
            if closed == false {
                // A failed subscription or request is feature-level evidence.
                // Native Iroh closure is observed independently by the RPC session.
                if trigger == .subscriptionStartFailed || trigger == .eventStreamEnded {
                    self.resyncTerminalOutput(
                        reason: "event_subscription_repair",
                        restartEventStream: true,
                        recoversConnectionOnSubscriptionFailure: false
                    )
                }
                return
            }
            self.recoverClosedControlSession(trigger: trigger, expectedClient: expectedClient)
        }
    }

    func recoverClosedControlSession(
        trigger: RecoveryTrigger,
        expectedClient: MobileCoreRPCClient
    ) {
        guard remoteClient === expectedClient, connectionState == .connected else { return }
        guard foregroundRefreshIsActive else {
            pendingInactiveRecoveryTrigger = trigger
            return
        }

        if connectionRecoveryOwner.isRedialingOrValidating {
            let replacementIsInstalled = connectionRecoveryOwner.isValidatingReplacement
                || connectionRecoveryOwner.activeAttempt?.sourceConnectionGeneration != connectionGeneration
            guard replacementIsInstalled else { return }
            guard failConnectionRecoveryReplacement(failure: .connectionClosed) else { return }
            connectionState = .disconnected
            macConnectionStatus = .unavailable
            clearRemoteConnectionContext()
            applyConnectionRecoveryOwnerState()
            armAutomaticReconnectRetryAfterFailedAttempt(
                failure: .connectionClosed,
                stackUserID: lastReconnectStackUserID
            )
            return
        }

        let superseding = connectionRecoveryOwner.supersedeProbeWithRedial(
            trigger: trigger.description,
            sourceConnectionGeneration: connectionGeneration
        )
        if superseding != nil,
           workspaceListRecoveryActive,
           workspaceListRecoveryConnectionAttemptID != nil {
            workspaceListRecoveryConnectionAttemptID = nil
            workspaceListRecoveryWaitingForConnectionAttempt = false
        }
        startConnectionRecovery(
            trigger: trigger,
            expectedClient: expectedClient,
            probeCurrentConnection: false,
            resyncAfterHealthy: false,
            preclaimedAttempt: superseding
        )
    }

    /// Replays the most recent recovery trigger that was parked while the
    /// scene was inactive. Called from `resumeForegroundRefresh()` after the
    /// foreground recovery passes, so a replay coalesces into any attempt
    /// they already started instead of stacking a second dial.
    func recoverPendingInactiveRecoveryIfNeeded() {
        guard foregroundRefreshIsActive,
              let trigger = pendingInactiveRecoveryTrigger else { return }
        pendingInactiveRecoveryTrigger = nil
        recoverMobileConnection(trigger: trigger)
    }

    private func beginConnectionRecovery(
        trigger: RecoveryTrigger,
        expectedClient: MobileCoreRPCClient?,
        probeCurrentConnection: Bool,
        resyncAfterHealthy: Bool
    ) {
        startConnectionRecovery(
            trigger: trigger,
            expectedClient: expectedClient,
            probeCurrentConnection: probeCurrentConnection,
            resyncAfterHealthy: resyncAfterHealthy,
            preclaimedAttempt: nil
        )
    }

    private func startConnectionRecovery(
        trigger: RecoveryTrigger,
        expectedClient: MobileCoreRPCClient?,
        probeCurrentConnection: Bool,
        resyncAfterHealthy: Bool,
        preclaimedAttempt: MobileConnectionRecoveryOwner.Attempt?,
        unansweredProbeIsDead: Bool = false
    ) {
        guard pairedMacStore != nil else {
            guard connectionState == .connected else { return }
            // Preview/legacy clients can have a live RPC shell without durable
            // pairing state. Liveness and network-path changes can rebuild that
            // listener on the existing client, but a definitively ended stream
            // cannot safely invent a redial route and must remain unavailable.
            switch trigger {
            case .liveness, .networkChange:
                resyncTerminalOutput(reason: trigger.description, restartEventStream: true)
            case .manual, .presencePush, .directoryChanged, .foreground, .eventStreamEnded,
                 .subscriptionStartFailed, .transportWriteTimedOut, .automaticBackoffExpired,
                 .connectionMethodChanged:
                markMacConnectionUnavailableIfNoStore()
            }
            return
        }
        var claimsWorkspaceRecovery = false
        if workspaceListRecoveryActive,
           workspaceListRecoveryWaitingForConnectionAttempt {
            let currentRecoveryTarget = workspaceListRecoveryTarget
            let recoveryOwnerMatches = currentRecoveryTarget?.macDeviceID
                    == workspaceListRecoveryOwnerID
                && currentRecoveryTarget?.instanceTag
                    == workspaceListRecoveryOwnerInstanceTag
            claimsWorkspaceRecovery = workspaceListRecoveryConnectionGeneration == connectionGeneration
                && recoveryOwnerMatches
            if !claimsWorkspaceRecovery {
                workspaceListRecoveryWaitingForConnectionAttempt = false
                workspaceListRecoveryConnectionAttemptID = nil
            }
        }
        let attempt = preclaimedAttempt ?? connectionRecoveryOwner.begin(
            trigger: trigger.description,
            sourceConnectionGeneration: connectionGeneration,
            probing: probeCurrentConnection
        )
        guard let attempt else { return }
        if claimsWorkspaceRecovery {
            workspaceListRecoveryConnectionAttemptID = attempt.id
            workspaceListRecoveryWaitingForConnectionAttempt = false
        }
        diagnosticLog?.record(DiagnosticEvent(
            .recoveryStarted,
            surface: attempt.diagnosticID,
            a: activeRoute.map { DiagnosticTransportKind($0.kind).rawValue }
                ?? DiagnosticTransportKind.unknown.rawValue,
            b: trigger.diagnosticCode,
            c: activePeerDiagnosticAlias.map(Int.init)
        ))
        applyConnectionRecoveryOwnerState()
        if probeCurrentConnection, unansweredProbeIsDead {
            scheduleForegroundProbeIndicator(for: attempt)
        }
        let stackUserID = lastReconnectStackUserID ?? identityProvider?.currentUserID

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await withTaskCancellationHandler {
                defer { self.connectionRecoveryOwner.clearTask(for: attempt) }
                guard self.connectionRecoveryOwner.isCurrent(attempt) else { return }

                if probeCurrentConnection, let expectedClient {
                    let epochAtProbeStart = self.foregroundResumeEpoch
                    let workspaceProbe = await self.reloadWorkspaceListProbe(
                        timeoutNanoseconds: self.runtime?.livenessProbeTimeoutNanoseconds
                    )
                    var healthy = workspaceProbe.didRefresh || workspaceProbe.didAnswer
                    guard !Task.isCancelled,
                          self.connectionRecoveryOwner.isCurrent(attempt),
                          self.remoteClient === expectedClient,
                          self.connectionGeneration == attempt.sourceConnectionGeneration else {
                        self.releaseStaleProbe(attempt)
                        return
                    }
                    if !workspaceProbe.didAnswer, unansweredProbeIsDead,
                       self.lastBackgroundedAt == nil,
                       self.foregroundResumeEpoch == epochAtProbeStart,
                       await expectedClient.isTransportClosed() == false {
                        // One failed probe is ambiguous right after resume:
                        // relay paths may still be re-establishing, the
                        // state-sync fetch may share a stalled runner, and an
                        // error reply proves the Mac is alive. Confirm with a
                        // fresh, direct request before replacing a session
                        // whose native connection still reads open.
                        guard !Task.isCancelled,
                              self.connectionRecoveryOwner.isCurrent(attempt),
                              self.remoteClient === expectedClient else {
                            self.releaseStaleProbe(attempt)
                            return
                        }
                        healthy = await self.macAnswersLivenessRequest(
                            client: expectedClient,
                            timeoutNanoseconds: self.runtime?.livenessProbeTimeoutNanoseconds
                        )
                        guard !Task.isCancelled,
                              self.connectionRecoveryOwner.isCurrent(attempt),
                              self.remoteClient === expectedClient,
                              self.connectionGeneration == attempt.sourceConnectionGeneration else {
                            self.releaseStaleProbe(attempt)
                            return
                        }
                    }
                    if healthy {
                        guard self.completeConnectionRecovery(attempt) else { return }
                        self.markMacConnectionHealthy()
                        if resyncAfterHealthy {
                            self.resyncTerminalOutput(
                                reason: "connectionRecovery.\(trigger)",
                                restartEventStream: true
                            )
                        } else {
                            // Retaining the terminal subscription must not
                            // skip foreground notification cleanup. Wait for
                            // this probe so recovery keeps ownership of dialing.
                            self.scheduleNotificationReconcile(client: expectedClient)
                        }
                        self.applyConnectionRecoveryOwnerState()
                        return
                    }
                    let transportClosed = await expectedClient.isTransportClosed()
                    guard !Task.isCancelled,
                          self.connectionRecoveryOwner.isCurrent(attempt),
                          self.remoteClient === expectedClient,
                          self.connectionGeneration == attempt.sourceConnectionGeneration else {
                        self.releaseStaleProbe(attempt)
                        return
                    }
                    let spannedBackground = self.lastBackgroundedAt != nil
                        || self.foregroundResumeEpoch != epochAtProbeStart
                    if transportClosed == false, !unansweredProbeIsDead {
                        // A slow application response after a path change or
                        // resume does not invalidate the native connection.
                        _ = self.completeConnectionRecovery(attempt)
                        self.markMacConnectionHealthy()
                        // The probe timed out, so the control request does
                        // not prove that the terminal event stream survived
                        // the background transition. Keep the native session
                        // and repair only the feature lane that can leave a
                        // mounted Ghostty surface blank.
                        if resyncAfterHealthy {
                            self.resyncTerminalOutput(
                                reason: "connectionRecovery.\(trigger).transportAlive",
                                restartEventStream: true
                            )
                        } else {
                            self.scheduleNotificationReconcile(client: expectedClient)
                        }
                        self.applyConnectionRecoveryOwnerState()
                        return
                    }
                    if spannedBackground {
                        // The probe spanned a background window: its wall-clock
                        // deadline burned while the process was suspended, so
                        // the timeout is not evidence of a dead connection.
                        // Abandon this attempt without teardown; if we are
                        // foreground again, probe once more with a fresh deadline.
                        MobileDebugLog.anchormux(
                            "connection.recovery probe abandoned: spanned background window"
                        )
                        _ = self.connectionRecoveryOwner.complete(attempt)
                        self.applyConnectionRecoveryOwnerState()
                        if self.lastBackgroundedAt == nil {
                            self.recoverForegroundConnectionIfNeeded(
                                resyncAfterHealthy: resyncAfterHealthy,
                                afterLongBackground: unansweredProbeIsDead
                            )
                        }
                        return
                    }
                    if transportClosed == false {
                        // Long-background return: the native connection
                        // still reads open, but the Mac answered neither
                        // probe. The Mac likely idled the session out while
                        // the phone was suspended; retaining it would show
                        // Connected over a dead session until native idle
                        // detection fires, so replace it now.
                        MobileDebugLog.anchormux(
                            "connection.recovery unanswered probe after long background; "
                                + "redialing attempt=\(attempt.id.uuidString)"
                        )
                    }
                }

                guard !Task.isCancelled,
                      self.connectionRecoveryOwner.transitionToRedialing(attempt) else { return }
                if let expectedClient {
                    guard self.remoteClient === expectedClient else { return }
                    self.retireRemoteClientForConnectionRecovery()
                    self.applyConnectionRecoveryOwnerState()
                    MobileDebugLog.anchormux(
                        "connection.recovery waiting for physical transport drain "
                            + "attempt=\(attempt.id.uuidString)"
                    )
                    // Bounded: teardown and physical close keep running in the
                    // abandoned task either way (their awaits do not throw on
                    // cancellation), and the shared route registry admits one
                    // recovery dial while physical cleanups remain pending. An
                    // unbounded wait here let a single wedged close (80s
                    // observed) starve the redial long past the restoring
                    // window while the user watched Not Connected.
                    let drain = await Self.raceAgainstDeadline(
                        nanoseconds: Self.recoveryTransportDrainDeadlineNanoseconds
                    ) {
                        await expectedClient.disconnectAndWaitForTransportDrain()
                    }
                    guard !Task.isCancelled,
                          self.connectionRecoveryOwner.isCurrent(attempt) else { return }
                    MobileDebugLog.anchormux(
                        drain.didTimeOut
                            ? "connection.recovery transport drain deadline expired; "
                                + "dialing anyway attempt=\(attempt.id.uuidString)"
                            : "connection.recovery physical transport drained "
                                + "attempt=\(attempt.id.uuidString)"
                    )
                }
                self.applyConnectionRecoveryOwnerState()

                // Recovery uses authenticated local Iroh state first. A stuck
                // account-backup fetch must not block a known EndpointID from
                // dialing; normal launch reconnect still refreshes first. The
                // shared reconnect entry owns the hard deadline after claiming
                // its generation synchronously, so every lifecycle caller gets
                // the same wedge protection without a second race here.
                let reconnectGenerationBeforeAttempt =
                    self.storedMacReconnectGeneration
                let reconnectOutcome = await self.reconnectActiveMacOutcome(
                    stackUserID: stackUserID,
                    refreshBackupBeforeDial: false
                )
                guard !Task.isCancelled,
                      self.connectionRecoveryOwner.isCurrent(attempt) else { return }
                guard self.settleConnectionRecovery(
                    attempt,
                    outcome: reconnectOutcome,
                    connectionGeneration: self.connectionGeneration,
                    reconnectGenerationBeforeAttempt: reconnectGenerationBeforeAttempt
                ) else { return }
                if !reconnectOutcome.didConnect {
                    self.connectionState = .disconnected
                    self.macConnectionStatus = .unavailable
                    self.clearRemoteConnectionContext()
                }
                self.applyConnectionRecoveryOwnerState()
            } onCancel: {
                MobileDebugLog.anchormux(
                    "connection.recovery cancelled trigger=\(trigger.description) attempt=\(attempt.id.uuidString)"
                )
            }
        }
        connectionRecoveryOwner.install(task, for: attempt)
        startConnectionRecoveryAttemptDeadline(attempt)
    }

    /// Ceiling spanning one whole recovery-owner attempt (transport drain,
    /// stored-Mac dial, replacement validation).
    static var connectionRecoveryAttemptDeadlineSeconds: TimeInterval { 90 }

    /// Bound on the recovery path's physical transport drain wait.
    static var recoveryTransportDrainDeadlineNanoseconds: UInt64 { 10_000_000_000 }

    /// Fails the owner attempt if it is somehow still unsettled at the
    /// ceiling, then schedules the next automatic attempt through the
    /// transient backoff. Every inner phase already carries its own deadline;
    /// this exists so an await that escapes them (a wedged FFI close, a
    /// continuation that never resumes) degrades into a bounded outage
    /// instead of an owner that silently coalesces every later trigger.
    private func startConnectionRecoveryAttemptDeadline(
        _ attempt: MobileConnectionRecoveryOwner.Attempt
    ) {
        connectionRecoveryAttemptDeadlineTask?.cancel()
        let seconds = Self.connectionRecoveryAttemptDeadlineSeconds
        connectionRecoveryAttemptDeadlineTask = Task { @MainActor [weak self] in
            try? await ContinuousClock().sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled else { return }
            guard self.connectionRecoveryOwner.isCurrent(attempt),
                  self.connectionRecoveryOwner.isRedialingOrValidating else { return }
            MobileDebugLog.anchormux(
                "connection.recovery attempt deadline forced failure "
                    + "trigger=\(attempt.trigger) attempt=\(attempt.id.uuidString)"
            )
            guard self.connectionRecoveryOwner.failReplacement() != nil else { return }
            self.recordConnectionRecoveryFailed(attempt, failure: .timedOut)
            self.connectionState = .disconnected
            self.macConnectionStatus = .unavailable
            self.clearRemoteConnectionContext()
            self.applyConnectionRecoveryOwnerState()
            self.armAutomaticReconnectRetryAfterFailedAttempt(
                failure: .timedOut,
                stackUserID: self.lastReconnectStackUserID
            )
        }
    }

    @discardableResult
    func completeConnectionRecovery(
        _ attempt: MobileConnectionRecoveryOwner.Attempt
    ) -> Bool {
        guard connectionRecoveryOwner.complete(attempt) else { return false }
        recordConnectionRecoverySucceeded(attempt)
        return true
    }

    @discardableResult
    func settleSuccessfulConnectionRecovery(
        _ attempt: MobileConnectionRecoveryOwner.Attempt,
        connectionGeneration: UUID
    ) -> Bool {
        if lastSuccessfulTerminalSubscription?.connectionGeneration
            == connectionGeneration {
            return completeConnectionRecovery(attempt)
        }
        return connectionRecoveryOwner.transitionToValidation(
            attempt,
            connectionGeneration: connectionGeneration
        )
    }

    @discardableResult
    /// Settles a recovery attempt from its reconnect outcome. Returns `true`
    /// when the caller must tear the connection down.
    ///
    /// A recovery that did not connect never owns the live connection, so it
    /// must not tear down one that another path established (a user retry,
    /// a Mac switch). It stands down instead, and fails only when no newer
    /// reconnect is left that could still connect.
    /// `reconnectGenerationBeforeAttempt` separates reconnects started after
    /// this attempt from older ones; `nil` treats every in-flight reconnect as
    /// newer.
    func settleConnectionRecovery(
        _ attempt: MobileConnectionRecoveryOwner.Attempt,
        outcome: StoredMacReconnectOutcome,
        connectionGeneration: UUID,
        reconnectGenerationBeforeAttempt: Int? = nil
    ) -> Bool {
        let failure: DiagnosticFailureKind
        switch outcome {
        case .connected:
            return settleSuccessfulConnectionRecovery(
                attempt,
                connectionGeneration: connectionGeneration
            )
        case .failed(let kind):
            failure = kind
        case .superseded:
            failure = .superseded
        }
        guard newerStoredMacReconnectOwnsConnection(
            than: reconnectGenerationBeforeAttempt
        ) else {
            return failConnectionRecovery(attempt, failure: failure)
        }
        standDownConnectionRecovery(attempt, failure: failure)
        return false
    }

    /// Defers this attempt's verdict to the connection or newer reconnect
    /// that owns the shell now, without touching either.
    private func standDownConnectionRecovery(
        _ attempt: MobileConnectionRecoveryOwner.Attempt,
        failure: DiagnosticFailureKind
    ) {
        guard connectionRecoveryOwner.standDownForNewerOwner(attempt) else { return }
        recordConnectionRecoveryFailed(attempt, failure: failure)
        settleStoodDownConnectionRecoveryIfOwnerless()
        applyConnectionRecoveryOwnerState()
    }

    /// Resolves a stood-down recovery once no newer reconnect is in flight:
    /// quietly when a connection is live, otherwise as a failed recovery so
    /// the UI offers Retry instead of staying at Reconnecting.
    func settleStoodDownConnectionRecoveryIfOwnerless() {
        guard case .supersededAwaitingOwner = connectionRecoveryOwner.phase else { return }
        let connected = hasActiveMacConnection
        guard connected || storedMacReconnectGenerationsInFlight.isEmpty else { return }
        _ = connectionRecoveryOwner.settleStoodDownAttempt(connected: connected)
        applyConnectionRecoveryOwnerState()
    }

    @discardableResult
    func failConnectionRecovery(
        _ attempt: MobileConnectionRecoveryOwner.Attempt,
        failure: DiagnosticFailureKind
    ) -> Bool {
        guard connectionRecoveryOwner.fail(attempt) else { return false }
        recordConnectionRecoveryFailed(attempt, failure: failure)
        return true
    }

    @discardableResult
    func failConnectionRecoveryReplacement(
        failure: DiagnosticFailureKind
    ) -> Bool {
        guard let attempt = connectionRecoveryOwner.failReplacement() else { return false }
        recordConnectionRecoveryFailed(attempt, failure: failure)
        return true
    }

    private func recordConnectionRecoverySucceeded(
        _ attempt: MobileConnectionRecoveryOwner.Attempt
    ) {
        diagnosticLog?.record(DiagnosticEvent(
            .recoverySucceeded,
            surface: attempt.diagnosticID,
            a: activeRoute.map { DiagnosticTransportKind($0.kind).rawValue }
                ?? DiagnosticTransportKind.unknown.rawValue,
            c: activePeerDiagnosticAlias.map(Int.init)
        ))
    }

    private func recordConnectionRecoveryFailed(
        _ attempt: MobileConnectionRecoveryOwner.Attempt,
        failure: DiagnosticFailureKind
    ) {
        diagnosticLog?.record(DiagnosticEvent(
            .recoveryFailed,
            surface: attempt.diagnosticID,
            a: activeRoute.map { DiagnosticTransportKind($0.kind).rawValue }
                ?? DiagnosticTransportKind.unknown.rawValue,
            b: failure.rawValue,
            c: activePeerDiagnosticAlias.map(Int.init)
        ))
    }

    /// A peer alias is stable for this process but never exports the Mac ID.
    private var activePeerDiagnosticAlias: UInt32? {
        DiagnosticCorrelation().handle(
            for: activeTicket?.macDeviceID ?? foregroundMacDeviceID
        )
    }

    func recordSuccessfulTerminalSubscription(
        connectionGeneration: UUID,
        listenerID: UUID? = nil
    ) {
        lastSuccessfulTerminalSubscription =
            MobileTerminalSubscriptionValidation(
                connectionGeneration: connectionGeneration,
                listenerID: listenerID
            )
        let attempt = connectionRecoveryOwner.activeAttempt
        if connectionRecoveryOwner.completeValidation(connectionGeneration: connectionGeneration),
           let attempt {
            recordConnectionRecoverySucceeded(attempt)
            applyConnectionRecoveryOwnerState()
        }
    }

    func applyConnectionRecoveryOwnerState() {
        if !connectionRecoveryOwner.isActive {
            // The attempt settled (or was cancelled); its lifetime bounds the
            // ceiling watchdog.
            connectionRecoveryAttemptDeadlineTask?.cancel()
            connectionRecoveryAttemptDeadlineTask = nil
        }
        if let indicatorAttemptID = foregroundProbeIndicatorAttemptID,
           connectionRecoveryOwner.probingAttemptID != indicatorAttemptID {
            foregroundProbeIndicatorTask?.cancel()
            foregroundProbeIndicatorTask = nil
            foregroundProbeIndicatorAttemptID = nil
            foregroundProbeIndicatorIsVisible = false
        }
        switch connectionRecoveryOwner.phase {
        case .idle:
            isRecoveringConnection = false
            connectionRecoveryFailed = false
        case .probing:
            // A probe is a background health check on a connection still
            // believed healthy: the terminal stays interactive and the visible
            // status untouched. Only an actual redial may surface reconnecting
            // UI (the picker status line and terminal status pill), except a
            // long-background probe that outlived its grace: the session may
            // be half-open, so the user sees Reconnecting while it settles.
            isRecoveringConnection = foregroundProbeIndicatorIsVisible
                && connectionState == .connected
            connectionRecoveryFailed = false
        case .redialing, .validatingReplacement:
            isRecoveringConnection = true
            connectionRecoveryFailed = false
            markMacConnectionReconnecting()
        case .supersededAwaitingOwner:
            // A newer reconnect owns the visible state until it settles.
            isRecoveringConnection = true
            connectionRecoveryFailed = false
        case .failed:
            isRecoveringConnection = false
            connectionRecoveryFailed = true
            if connectionState != .connected { macConnectionStatus = .unavailable }
        }
    }

    /// Shows Reconnecting for a long-background foreground probe that has
    /// not settled within the grace. Input stays enabled throughout; only the
    /// status line and title spinner change.
    private func scheduleForegroundProbeIndicator(
        for attempt: MobileConnectionRecoveryOwner.Attempt
    ) {
        foregroundProbeIndicatorTask?.cancel()
        foregroundProbeIndicatorAttemptID = attempt.id
        foregroundProbeIndicatorIsVisible = false
        let clock = foregroundProbeIndicatorClock
        foregroundProbeIndicatorTask = Task { @MainActor [weak self] in
            do {
                try await clock.sleep(for: Self.foregroundProbeIndicatorGrace)
            } catch {
                return
            }
            guard let self, !Task.isCancelled,
                  self.foregroundProbeIndicatorAttemptID == attempt.id,
                  self.connectionRecoveryOwner.probingAttemptID == attempt.id,
                  self.connectionState == .connected else { return }
            self.foregroundProbeIndicatorTask = nil
            self.foregroundProbeIndicatorIsVisible = true
            self.applyConnectionRecoveryOwnerState()
        }
    }

    /// Settles a probe whose session was torn down or replaced under it,
    /// for example by an authorization failure during the probe request.
    /// Nothing else leaves the probing phase, so without this the owner
    /// would swallow every later recovery trigger.
    private func releaseStaleProbe(_ attempt: MobileConnectionRecoveryOwner.Attempt) {
        guard connectionRecoveryOwner.probingAttemptID == attempt.id else { return }
        connectionRecoveryOwner.cancelProbing()
        applyConnectionRecoveryOwnerState()
    }

    /// Confirms whether the Mac still serves this session with one direct
    /// request that bypasses the coalesced workspace-list and state-sync
    /// fetches. Any reply, including an RPC error, proves the session is
    /// alive; only a timeout or closed transport counts as unanswered.
    private func macAnswersLivenessRequest(
        client: MobileCoreRPCClient,
        timeoutNanoseconds: UInt64?
    ) async -> Bool {
        do {
            _ = try await client.sendRequest(
                MobileCoreRPCClient.requestData(method: "mobile.host.status", params: [:]),
                timeoutNanoseconds: timeoutNanoseconds ?? runtime?.rpcRequestTimeoutNanoseconds
            )
            return true
        } catch let error as MobileShellConnectionError {
            switch error {
            case .requestTimedOut, .transportWriteTimedOut, .connectionClosed:
                return false
            default:
                if remoteClient === client {
                    _ = disconnectForAuthorizationFailureIfNeeded(error)
                }
                return true
            }
        } catch {
            return false
        }
    }

    private func markMacConnectionUnavailableIfNoStore() {
        macConnectionStatus = .unavailable
        isRecoveringConnection = false
        connectionRecoveryFailed = true
    }

    static func storedMacTicket(
        name: String,
        routes: [CmxAttachRoute],
        pairedMacDeviceID: String
    ) throws -> CmxAttachTicket {
        try CmxAttachTicket(
            workspaceID: "stored-workspace",
            terminalID: nil,
            macDeviceID: pairedMacDeviceID,
            macDisplayName: name,
            macPairingCompatibilityVersion: CmxMobileDefaults.pairingCompatibilityVersion,
            routes: routes
        )
    }

    /// Reconnects an already-paired Mac through its full route set.
    ///
    /// This path is used only when the set contains an authenticated Iroh peer
    /// route or an exact locally authorized Tailscale route. Automatic and
    /// Direct use Iroh; Tailscale uses only the authorized Tailscale endpoint.
    /// The synthetic ticket names the already-paired device and never creates a
    /// new pairing.
    func connectStoredMacRoutes(
        name: String,
        routes: [CmxAttachRoute],
        pairedMacDeviceID: String,
        legacyTailscaleRoutes: [CmxAttachRoute] = [],
        ifStillCurrent: (() -> Bool)? = nil
    ) async {
        let ticket: CmxAttachTicket
        do {
            ticket = try Self.storedMacTicket(
                name: name,
                routes: routes,
                pairedMacDeviceID: pairedMacDeviceID
            )
            _ = try await connect(
                ticket: ticket,
                legacyTailscaleRoutes: legacyTailscaleRoutes,
                pairedMacDeviceID: pairedMacDeviceID,
                ifStillCurrent: ifStillCurrent
            )
        } catch {
            guard ifStillCurrent?() ?? true else { return }
            mobileShellLog.warning(
                "stored route reconnect failed mac=\(pairedMacDeviceID, privacy: .public) error=\(String(describing: error), privacy: .private)"
            )
            if disconnectForAuthorizationFailureIfNeeded(error) { return }
            connectionState = .disconnected
            macConnectionStatus = .unavailable
            clearRemoteConnectionContext()
        }
    }

    /// Connects an existing pairing through its selected transport. Automatic
    /// and Direct may use Iroh. Tailscale uses only an exact locally authorized
    /// Tailscale route, even when the pairing also advertises Iroh.
    @discardableResult
    func connectStoredMac(
        name: String,
        routes: [CmxAttachRoute],
        pairedMacDeviceID: String,
        legacyTailscaleRoutes: [CmxAttachRoute] = [],
        recordsPairingAttempt: Bool = false,
        ifStillCurrent: (() -> Bool)? = nil
    ) async -> Bool {
        (await connectStoredMacOutcome(
            name: name,
            routes: routes,
            pairedMacDeviceID: pairedMacDeviceID,
            instanceTag: nil,
            legacyTailscaleRoutes: legacyTailscaleRoutes,
            recordsPairingAttempt: recordsPairingAttempt,
            ifStillCurrent: ifStillCurrent
        )).didConnect
    }

    func connectStoredMacHost(
        name: String,
        host: String,
        port: Int,
        pairedMacDeviceID: String,
        instanceTag: String? = nil,
        ifStillCurrent: (() -> Bool)? = nil
    ) async {
        _ = await connectManualHost(
            name: name,
            host: host,
            port: port,
            pairedMacDeviceID: pairedMacDeviceID,
            instanceTagExpectation: macInstanceTagAuthority.expectation(
                storedInstanceTag: instanceTag
            ),
            recordsPairingAttempt: false,
            ifStillCurrent: ifStillCurrent
        )
    }

    /// Reconnects a stored Mac through its Iroh-pinned route set while also
    /// enforcing the authenticated app-instance authority captured by storage.
    @discardableResult
    func connectStoredMac(
        name: String,
        routes: [CmxAttachRoute],
        pairedMacDeviceID: String,
        instanceTag: String?,
        legacyTailscaleRoutes: [CmxAttachRoute] = [],
        automaticReconnectAccountID: String? = nil,
        recordsPairingAttempt: Bool = false,
        ifStillCurrent: (() -> Bool)? = nil
    ) async -> Bool {
        (await connectStoredMacOutcome(
            name: name,
            routes: routes,
            pairedMacDeviceID: pairedMacDeviceID,
            instanceTag: instanceTag,
            legacyTailscaleRoutes: legacyTailscaleRoutes,
            automaticReconnectAccountID: automaticReconnectAccountID,
            recordsPairingAttempt: recordsPairingAttempt,
            ifStillCurrent: ifStillCurrent
        )).didConnect
    }

    func connectStoredMacOutcome(
        name: String,
        routes: [CmxAttachRoute],
        pairedMacDeviceID: String,
        instanceTag: String?,
        legacyTailscaleRoutes: [CmxAttachRoute] = [],
        automaticReconnectAccountID: String? = nil,
        recordsPairingAttempt: Bool = false,
        knownPairing: MobilePairedMac? = nil,
        preconnectedClient: MobileCoreRPCClient? = nil,
        ifStillCurrent: (() -> Bool)? = nil
    ) async -> StoredMacReconnectOutcome {
        await connectStoredMacOutcome(
            name: name,
            routes: routes,
            pairedMacDeviceID: pairedMacDeviceID,
            instanceTagExpectation: macInstanceTagAuthority.expectation(
                storedInstanceTag: instanceTag
            ),
            legacyTailscaleRoutes: legacyTailscaleRoutes,
            automaticReconnectAccountID: automaticReconnectAccountID,
            recordsPairingAttempt: recordsPairingAttempt,
            knownPairing: knownPairing,
            preconnectedClient: preconnectedClient,
            ifStillCurrent: ifStillCurrent
        )
    }

    /// The method, Direct allowlist, and pinned route order a stored-route
    /// dial uses. Concurrent zero-touch dials build their client from this
    /// same plan so the foreground connect can adopt it without redialing.
    struct StoredMacDialPlan {
        let method: MobileConnectionMethod
        /// Direct's Iroh address allowlist; `nil` for every other method. An
        /// empty allowlist means Direct has nothing it may dial.
        let methodPinnedCandidates: [CmxIrohDirectDialCandidate]?
        let routes: [CmxAttachRoute]
    }

    func storedMacDialPlan(
        routes: [CmxAttachRoute],
        pairedMacDeviceID: String,
        expectedInstanceTag: String?,
        legacyTailscaleRoutes: [CmxAttachRoute],
        knownPairing: MobilePairedMac?
    ) -> StoredMacDialPlan {
        // The caller's freshly loaded row is authoritative for the method:
        // during startup restore the published `pairedMacs` list backing the
        // by-ID resolver is not loaded yet and would silently fall back to
        // automatic, dialing the wrong lane.
        let resolvedMethod = knownPairing.map { connectionMethod(for: $0) }
            ?? connectionMethod(
                forMacDeviceID: pairedMacDeviceID,
                instanceTag: expectedInstanceTag
            )
        // Direct is the only method that supplies an Iroh address allowlist.
        // Tailscale selects an authorized raw Tailscale route below and must
        // never be converted into an Iroh dial, even when both route kinds are
        // advertised by the pairing.
        let methodPinnedCandidates: [CmxIrohDirectDialCandidate]?
        if resolvedMethod == .direct {
            methodPinnedCandidates = irohMethodPinnedDialCandidates(
                forMacDeviceID: pairedMacDeviceID,
                instanceTag: expectedInstanceTag,
                knownPairing: knownPairing
            ) ?? []
        } else {
            methodPinnedCandidates = nil
        }
        let supportedKinds = runtime?.supportedRouteKinds ?? []
        var pinnedRoutes = Self.storedReconnectRoutes(
            routes,
            supportedKinds: supportedKinds,
            preferNonLoopback: Self.prefersNonLoopbackRoutes,
            tailscaleRequirement: resolvedMethod == .tailscale
                ? Self.TailscaleRouteRequirement(
                    macDeviceID: pairedMacDeviceID,
                    grantRoutes: legacyTailscaleRoutes
                )
                : nil,
            legacyTailscaleCompatibility: resolvedMethod == .automatic
                ? Self.TailscaleRouteRequirement(
                    macDeviceID: pairedMacDeviceID,
                    grantRoutes: legacyTailscaleRoutes
                )
                : nil
        )
        if methodPinnedCandidates != nil {
            // Direct never rides the dev loopback or any host/port lane: the
            // allowlist constrains the Iroh dial exclusively.
            pinnedRoutes = pinnedRoutes.filter { $0.kind == .iroh }
        }
        return StoredMacDialPlan(
            method: resolvedMethod,
            methodPinnedCandidates: methodPinnedCandidates,
            routes: pinnedRoutes
        )
    }

    /// Connects through a stored route set while enforcing the caller's exact
    /// authenticated instance-authority requirement.
    @discardableResult
    private func connectStoredMacOutcome(
        name: String,
        routes: [CmxAttachRoute],
        pairedMacDeviceID: String,
        instanceTagExpectation: MobileMacInstanceTagExpectation,
        legacyTailscaleRoutes: [CmxAttachRoute] = [],
        automaticReconnectAccountID: String? = nil,
        recordsPairingAttempt: Bool = false,
        knownPairing: MobilePairedMac? = nil,
        preconnectedClient: MobileCoreRPCClient? = nil,
        ifStillCurrent: (() -> Bool)? = nil
    ) async -> StoredMacReconnectOutcome {
        // A preconnected client is owned by this call from here on: `connect`
        // adopts it for its matching route and disconnects it otherwise.
        // Every exit that never reaches `connect` must release it here.
        var unconsumedPreconnectedClient = preconnectedClient
        defer {
            if let unconsumedPreconnectedClient {
                unconsumedPreconnectedClient.retire()
                Task { await unconsumedPreconnectedClient.disconnect() }
            }
        }
        guard ifStillCurrent?() ?? true else { return .superseded }
        let plan = storedMacDialPlan(
            routes: routes,
            pairedMacDeviceID: pairedMacDeviceID,
            expectedInstanceTag: instanceTagExpectation.expectedTag,
            legacyTailscaleRoutes: legacyTailscaleRoutes,
            knownPairing: knownPairing
        )
        let resolvedMethod = plan.method
        let methodPinnedCandidates = plan.methodPinnedCandidates
        if let methodPinnedCandidates, methodPinnedCandidates.isEmpty {
            applyOperationalError(MobileShellConnectionError.insecureManualRoute)
            return .failed(.unsupportedRoute)
        }
        let supportedKinds = runtime?.supportedRouteKinds ?? []
        let pinnedRoutes = plan.routes
        guard let firstRoute = pinnedRoutes.first else {
            applyOperationalError(MobileShellConnectionError.insecureManualRoute)
            return .failed(.unsupportedRoute)
        }

        var outcome: StoredMacReconnectOutcome = .failed(.unknown)

        let hasAuthorizedLegacyTailscaleRoute = pinnedRoutes.contains { route in
            Self.legacyTailscaleAuthorizationEvidence(
                for: route,
                macDeviceID: pairedMacDeviceID,
                persistedRoutes: legacyTailscaleRoutes
            ) != nil
        }
        if firstRoute.kind == .iroh || hasAuthorizedLegacyTailscaleRoute {
            do {
                let ticket = try Self.storedMacTicket(
                    name: name,
                    routes: pinnedRoutes,
                    pairedMacDeviceID: pairedMacDeviceID
                )
                let preconnectedClient = unconsumedPreconnectedClient
                unconsumedPreconnectedClient = nil
                let noThrowFailure = try await connect(
                    ticket: ticket,
                    legacyTailscaleRoutes: legacyTailscaleRoutes,
                    directOnlyDialCandidates: methodPinnedCandidates,
                    resolvedConnectionMethod: resolvedMethod,
                    pairedMacDeviceID: pairedMacDeviceID,
                    instanceTagExpectation: instanceTagExpectation,
                    preconnectedClient: preconnectedClient,
                    ifStillCurrent: ifStillCurrent
                )
                guard ifStillCurrent?() ?? true else { return .superseded }
                if noThrowFailure == .noSupportedRoute {
                    outcome = .failed(.unsupportedRoute)
                }
            } catch {
                guard ifStillCurrent?() ?? true else { return .superseded }
                outcome = .failed(Self.diagnosticFailureKind(for: error))
                if let automaticReconnectAccountID {
                    recordAutomaticReconnectBackoff(
                        error: error,
                        accountID: automaticReconnectAccountID
                    )
                }
                if !disconnectForAuthorizationFailureIfNeeded(error) {
                    applyOperationalError(error)
                    connectionState = .disconnected
                    macConnectionStatus = .unavailable
                    clearRemoteConnectionContext()
                }
            }
        } else {
            let candidates = Self.reconnectHostPortRoutes(
                pinnedRoutes,
                supportedKinds: supportedKinds,
                preferNonLoopback: Self.prefersNonLoopbackRoutes
            )
            for route in candidates {
                guard ifStillCurrent?() ?? true else { return .superseded }
                _ = await connectManualHost(
                    name: name,
                    host: route.host,
                    port: route.port,
                    pairedMacDeviceID: pairedMacDeviceID,
                    instanceTagExpectation: instanceTagExpectation,
                    recordsPairingAttempt: recordsPairingAttempt,
                    ifStillCurrent: ifStillCurrent
                )
                if connectionState == .connected,
                   remoteClient != nil,
                   foregroundMacDeviceID == pairedMacDeviceID {
                    break
                }
            }
        }

        let connected = (ifStillCurrent?() ?? true)
            && connectionState == .connected
            && remoteClient != nil
            && foregroundMacDeviceID == pairedMacDeviceID
        if connected, let automaticReconnectAccountID {
            clearAutomaticReconnectBackoff(accountID: automaticReconnectAccountID)
        }
        return connected ? .connected : outcome
    }

    func automaticIrohReconnectIsBlocked(accountID: String) -> Bool {
        automaticReconnectBackoffOwner.isBlocked(
            accountID: accountID,
            now: runtime?.now() ?? Date()
        )
    }

    func recordAutomaticReconnectBackoff(error: any Error, accountID: String) {
        guard let retryAfterError = error as? any CmxRetryAfterProviding,
              let retryAfterSeconds = retryAfterError.retryAfterSeconds else { return }
        let now = runtime?.now() ?? Date()
        let retryAt = automaticReconnectBackoffOwner.record(
            accountID: accountID,
            retryAfterSeconds: retryAfterSeconds,
            now: now
        )
        scheduleAutomaticReconnectRetry(accountID: accountID, retryAt: retryAt, now: now)
    }

    /// A failed AUTOMATIC stored-Mac attempt must never end as silent dead
    /// air: schedule the next bounded attempt through the transient backoff
    /// owner (2s doubling to a 60s cap; the timer fires
    /// `.automaticBackoffExpired`). Reauth-shaped failures stop the loop
    /// because a redial cannot fix them and the reauth UI owns the next step.
    func armAutomaticReconnectRetryAfterFailedAttempt(
        failure: DiagnosticFailureKind,
        stackUserID: String?
    ) {
        guard failure != .authorizationFailed,
              failure != .accountMismatch,
              !connectionRequiresReauth else { return }
        guard isSignedIn, connectionState != .connected else { return }
        guard Self.shouldRecordReconnectBackoff(
            abandonedDialCount: abandonedReconnectDialCount
        ) else { return }
        guard let accountID = stackUserID ?? identityProvider?.currentUserID else {
            return
        }
        recordTransientAutomaticReconnectBackoff(accountID: accountID)
    }

    func recordTransientAutomaticReconnectBackoff(accountID: String) {
        let now = runtime?.now() ?? Date()
        let retryAt = automaticReconnectBackoffOwner.recordTransientFailure(
            accountID: accountID,
            now: now
        )
        scheduleAutomaticReconnectRetry(accountID: accountID, retryAt: retryAt, now: now)
    }

    func clearTransientAutomaticReconnectBackoff(accountID: String) {
        automaticReconnectBackoffOwner.clearTransientCooldown(accountID: accountID)
        let now = runtime?.now() ?? Date()
        if let retryAt = automaticReconnectBackoffOwner.retryAt, retryAt > now {
            scheduleAutomaticReconnectRetry(accountID: accountID, retryAt: retryAt, now: now)
        } else {
            automaticReconnectRetryTask?.cancel()
            automaticReconnectRetryTask = nil
            automaticReconnectRetryAccountID = nil
            automaticReconnectRetryAt = nil
        }
    }

    func clearAutomaticReconnectBackoff(accountID: String? = nil) {
        automaticReconnectBackoffOwner.clear(accountID: accountID)
        guard accountID == nil || automaticReconnectBackoffOwner.accountID == nil else { return }
        automaticReconnectRetryTask?.cancel()
        automaticReconnectRetryTask = nil
        automaticReconnectRetryAccountID = nil
        automaticReconnectRetryAt = nil
    }

    private func scheduleAutomaticReconnectRetry(
        accountID: String,
        retryAt: Date,
        now: Date
    ) {
        if automaticReconnectRetryTask != nil,
           automaticReconnectRetryAccountID == accountID,
           automaticReconnectRetryAt == retryAt {
            return
        }
        automaticReconnectRetryTask?.cancel()
        automaticReconnectRetryAccountID = accountID
        automaticReconnectRetryAt = retryAt
        let delay = max(0, retryAt.timeIntervalSince(now))
        automaticReconnectRetryTask = Task { @MainActor [weak self] in
            do {
                try await ContinuousClock().sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.identityProvider?.currentUserID == accountID,
                  self.automaticReconnectBackoffOwner.accountID == accountID,
                  self.automaticReconnectRetryAccountID == accountID,
                  self.automaticReconnectRetryAt == retryAt else { return }
            self.automaticReconnectRetryTask = nil
            self.automaticReconnectRetryAccountID = nil
            self.automaticReconnectRetryAt = nil
            guard self.isSignedIn, self.connectionState != .connected else { return }
            let currentNow = self.runtime?.now() ?? Date()
            if self.automaticReconnectBackoffOwner.isBlocked(
                accountID: accountID,
                now: currentNow
            ), let nextRetryAt = self.automaticReconnectBackoffOwner.retryAt {
                self.scheduleAutomaticReconnectRetry(
                    accountID: accountID,
                    retryAt: nextRetryAt,
                    now: currentNow
                )
                return
            }
            self.recoverMobileConnection(trigger: .automaticBackoffExpired)
        }
    }

    /// Connect the live session to a specific registry app instance (a tag on a
    /// device) using that instance's advertised routes.
    ///
    /// This is the device tree's tap-to-open for a tag that is not the currently
    /// connected one: it routes through the same ``connectManualHost`` path as
    /// the multi-Mac switcher. The current client remains live while the target
    /// authenticates and enters the live control session set after a successful
    /// handoff. The device becomes the active paired Mac after success, then the
    /// paired-Mac list refreshes. A no-op when the instance advertises no
    /// reachable route. Failure surfaces through ``connectionError`` like any
    /// other connect.
    ///
    /// If an incomplete terminal handoff retires the previous
    /// session before the target fails, the previously-active Mac is
    /// reconnected, so a bad target leaves the user where they were.
    /// - Parameters:
    ///   - device: The registry device the instance belongs to.
    ///   - instance: The tag/app-instance to connect to.
    public func connectToRegistryInstance(
        device: RegistryDevice,
        instance: RegistryAppInstance
    ) async {
        let scope = await currentScopeSnapshot()
        let supportedKinds = runtime?.supportedRouteKinds ?? []
        let candidateRoutes = Self.storedReconnectRoutes(
            instance.routes,
            supportedKinds: supportedKinds,
            preferNonLoopback: Self.prefersNonLoopbackRoutes
        )
        guard !candidateRoutes.isEmpty else {
            mobileShellLog.error(
                "connectToRegistryInstance: no reconnectable route device=\(device.deviceId, privacy: .public) tag=\(instance.tag, privacy: .public)"
            )
            return
        }
        if connectionState == .connected,
           MacPairingKey(
               macDeviceID: connectedMacDeviceID ?? "",
               instanceTag: activeMacInstanceTag
           ) == MacPairingKey(
               macDeviceID: device.deviceId,
               instanceTag: instance.tag
           ),
           let liveRoute = activeRoute,
           candidateRoutes.contains(where: {
               $0.id == liveRoute.id || $0.endpoint == liveRoute.endpoint
           }) {
            return
        }
        let previousActive = pairedMacs.first { $0.isActive }
        let connectedRoute = (await connectStoredMacOutcome(
            name: device.displayName ?? device.deviceId,
            routes: candidateRoutes,
            pairedMacDeviceID: device.deviceId,
            instanceTagExpectation: .require(instance.tag),
            recordsPairingAttempt: true
        )).didConnect
        guard connectedRoute else {
            if previousActive != nil, connectionState != .connected {
                _ = await reconnectActiveMacIfAvailable(stackUserID: identityProvider?.currentUserID)
            }
            return
        }
        if let scope, await !isScopeCurrent(scope) { return }
        await loadPairedMacs()
        await loadRegistryDevices()
    }

    /// Connect a live account-discovered Iroh Mac while requiring its broker
    /// advertised app-instance tag.
    @discardableResult
    func connectAccountDiscoveredIrohMac(
        _ mac: MobileDiscoveredIrohMac,
        accountID: String,
        ifStillCurrent: (() -> Bool)? = nil
    ) async -> Bool {
        let supportedKinds = runtime?.supportedRouteKinds ?? []
        let candidateRoutes = Self.storedReconnectRoutes(
            mac.routes,
            supportedKinds: supportedKinds,
            preferNonLoopback: Self.prefersNonLoopbackRoutes
        )
        guard candidateRoutes.contains(where: { $0.kind == .iroh }) else { return false }
        return (await connectStoredMacOutcome(
            name: mac.displayName ?? mac.deviceID,
            routes: candidateRoutes,
            pairedMacDeviceID: mac.deviceID,
            instanceTagExpectation: .require(mac.instanceTag),
            automaticReconnectAccountID: accountID,
            ifStillCurrent: ifStillCurrent
        )).didConnect
    }

    /// Re-fetch the authoritative workspace list from the connected Mac and apply
    /// it, awaiting the round-trip to completion.
    @discardableResult
    func reloadWorkspaceListFromMac(
        timeoutNanoseconds: UInt64? = nil
    ) async -> Bool {
        await reloadWorkspaceListProbe(
            timeoutNanoseconds: timeoutNanoseconds
        ).didRefresh
    }

    /// Workspace-list/state-sync probe result used by foreground recovery.
    /// Refresh application and transport liveness are intentionally separate:
    /// a server RPC error is a failed refresh but an answered request.
    @discardableResult
    func reloadWorkspaceListProbe(
        timeoutNanoseconds: UInt64? = nil
    ) async -> MobileStateSyncFetchOutcome {
        let diagnosticStartedAt = appDiagnosticNow()
        let diagnosticCorrelationID = foregroundMacDeviceID
        recordAppEvent(
            .workspaceListRefreshStarted,
            correlationID: diagnosticCorrelationID
        )
        guard let client = remoteClient else {
            recordAppEvent(
                .workspaceListRefreshFailed,
                correlationID: diagnosticCorrelationID,
                startedAt: diagnosticStartedAt,
                failure: .offline
            )
            return .unanswered
        }
        // While state sync v2 owns the list, do not build/serialize/send the
        // legacy full list at all (the Computers screen refreshes through here
        // every 10s; paying the full-list cost and discarding it defeats the
        // delta protocol). The cursor fetch is both the liveness probe and the
        // authoritative refresh, AWAITED so pull-to-refresh cannot report done
        // before state applied, with the caller's probe timeout honored.
        if stateSyncActive {
            let outcome = await performStateSyncFetchOutcome(
                client: client,
                timeoutNanoseconds: timeoutNanoseconds
            )
            recordAppEvent(
                outcome.didRefresh ? .workspaceListRefreshSucceeded : .workspaceListRefreshFailed,
                correlationID: diagnosticCorrelationID,
                startedAt: diagnosticStartedAt,
                failure: outcome.didRefresh ? nil : .unknown,
                count: outcome.didRefresh ? workspaces.count : nil
            )
            return outcome
        }
        var didReceiveResponse = false
        do {
            let request = try MobileCoreRPCClient.requestData(
                method: "mobile.workspace.list",
                params: [:]
            )
            let data = try await client.sendRequest(
                request,
                timeoutNanoseconds: timeoutNanoseconds ?? runtime?.rpcRequestTimeoutNanoseconds
            )
            didReceiveResponse = true
            let response = try MobileSyncWorkspaceListResponse.decode(data)
            guard !Task.isCancelled else {
                recordAppEvent(
                    .workspaceListRefreshFailed,
                    correlationID: diagnosticCorrelationID,
                    startedAt: diagnosticStartedAt,
                    failure: .cancelled
                )
                return .unanswered
            }
            guard remoteClient === client, connectionState == .connected else {
                recordAppEvent(
                    .workspaceListRefreshFailed,
                    correlationID: diagnosticCorrelationID,
                    startedAt: diagnosticStartedAt,
                    failure: .superseded
                )
                return .unanswered
            }
            // Re-check authority AFTER the await: negotiation can grant v2 in
            // the window while this legacy request was in flight, and applying
            // the captured full list then would overwrite newer mirror state.
            // The round-trip already proved liveness; the v2 mirror owns the
            // list, so report success without applying.
            if stateSyncActive {
                recordAppEvent(
                    .workspaceListRefreshSucceeded,
                    correlationID: diagnosticCorrelationID,
                    startedAt: diagnosticStartedAt,
                    count: workspaces.count
                )
                return .answered(didRefresh: true)
            }
            applyRemoteWorkspaceList(response, preferActiveTicketTarget: false)
            syncSelectedTerminalForWorkspace()
            recordAppEvent(
                .workspaceListRefreshSucceeded,
                correlationID: diagnosticCorrelationID,
                startedAt: diagnosticStartedAt,
                count: response.workspaces.count
            )
            return .answered(didRefresh: true)
        } catch {
            mobileShellLog.error(
                "workspace list event refresh failed: \(String(describing: error), privacy: .private)"
            )
            if remoteClient === client {
                _ = disconnectForAuthorizationFailureIfNeeded(error)
            }
            recordAppEvent(
                .workspaceListRefreshFailed,
                correlationID: diagnosticCorrelationID,
                startedAt: diagnosticStartedAt,
                failure: DiagnosticFailureKind.classify(error)
            )
            if didReceiveResponse {
                return .answered()
            }
            return Self.workspaceListProbeOutcome(for: error)
        }
    }

    private static func workspaceListProbeOutcome(for error: Error) -> MobileStateSyncFetchOutcome {
        guard let error = error as? MobileShellConnectionError else {
            return .unanswered
        }
        switch error {
        case .invalidResponse, .authorizationFailed, .accountMismatch, .rpcError:
            return .answered()
        case .connectionClosed, .requestTimedOut, .transportWriteTimedOut,
             .routeCleanupBlocked, .connectAttemptGated, .insecureManualRoute,
             .attachTicketExpired:
            return .unanswered
        }
    }

    /// - Parameter pairedMacDeviceID: the REAL paired-Mac device id when the caller
    ///   knows it (switch/reconnect/device-row paths). A manual host whose Mac lacks
    ///   `mobile.attach_ticket.create` connects via a synthetic `manual-…` ticket;
    ///   passing the real id keys the foreground aggregate state under it instead of
    ///   the synthetic id. `nil` for a genuinely manual/unknown host.

    /// Races `operation` against a wall-clock deadline. Returns the
    /// operation's value, or `nil` when the deadline expires first.
    ///
    /// Deliberately UNSTRUCTURED: a task group would structurally await the
    /// losing child, so a dial that ignores cancellation (the exact wedge
    /// this exists for) would suspend the race forever. Instead the
    /// operation runs in its own task that the deadline path abandons after
    /// a best-effort cancel; the once-guard is MainActor-confined so exactly
    /// one side resumes. An abandoned dial retains its captures until it
    /// eventually resolves — bounded by transport teardown and precisely the
    /// cost of not being wedged.
    /// Ceiling on concurrently outstanding abandoned (wedged) dials before
    /// automatic retries pause. A dial that resolves reclaims its slot and
    /// re-arms the automatic retry when still disconnected.
    static var maximumAbandonedReconnectDials: Int { 3 }

    static func shouldRecordReconnectBackoff(
        abandonedDialCount: Int
    ) -> Bool {
        abandonedDialCount < maximumAbandonedReconnectDials
    }

    /// The race result: `value` is nil when the deadline won, in which case
    /// `abandoned` is the still-running operation task so the caller can
    /// bound how many abandoned dials may exist at once and reclaim the slot
    /// when the task eventually resolves.
    struct DeadlineRaceOutcome<Value: Sendable>: Sendable {
        let value: Value?
        let abandoned: Task<Value, Never>?
        let didTimeOut: Bool
        let wasCancelled: Bool
    }

    static func raceAgainstDeadline<Value: Sendable>(
        nanoseconds: UInt64,
        sleep: @escaping RPCTaskTimeout.Sleep = RPCTaskTimeout.continuousClockSleep,
        _ operation: @escaping @Sendable () async -> Value
    ) async -> DeadlineRaceOutcome<Value> {
        let operationTask = Task { await operation() }
        // RPCTaskTimeout owns the deadline race through an actor. Keep the
        // operation itself separate so a cancellation-ignoring FFI dial does
        // not park the timeout scheduler; the returned handle accounts for
        // that abandoned work until it eventually resolves.
        let deadlineWaiter = Task<Value, any Error> {
            await operationTask.value
        }
        let value: Value?
        let didTimeOut: Bool
        let wasCancelled: Bool
        do {
            value = try await RPCTaskTimeout(sleep: sleep).value(
                deadlineWaiter,
                timeoutNanoseconds: nanoseconds
            )
            didTimeOut = false
            wasCancelled = false
        } catch {
            deadlineWaiter.cancel()
            operationTask.cancel()
            value = nil
            wasCancelled = Task.isCancelled || error is CancellationError
            didTimeOut = !wasCancelled
        }
        return DeadlineRaceOutcome(
            value: value,
            abandoned: value == nil ? operationTask : nil,
            didTimeOut: didTimeOut,
            wasCancelled: wasCancelled
        )
    }
}
