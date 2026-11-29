import AppKit
import CmuxNextActions
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextRemoteLocalhostService
import CmuxNextRemoteView

/// Cloud and account actions over the kept Cloud library (`CmuxNextCloud`):
/// Stack sign-in, `/api/vm`, and each machine's daemon tree. A machine is
/// the invocation's `machine:` target (a machine section's context menu or
/// CLI `--target machine:vm-…`), else, for a person's own gesture only, the
/// machine of the active window's workspace, else the only machine. Work runs in tasks; failures surface
/// as a sheet (and in the log), refusals reach the control socket.
enum CloudHandlers {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        let cloud = context.services.cloud
        let reason: @MainActor () -> String? = { cloud.unavailableReason }
        let signedInReason: @MainActor () -> String? = { cloud.unavailableReason ?? (cloud.isSignedIn ? nil : CloudStrings.signInFirst) }
        bindMachineActions(into: registry, context: context, reason: signedInReason)
        bindBrowserActions(into: registry, context: context, reason: signedInReason)
        CloudGitHubHandlers.bind(into: registry, context: context, reason: signedInReason)
        bindNetworkActions(into: registry, context: context, reason: signedInReason)
        bindDomainActions(into: registry, context: context, reason: signedInReason)
        bindListActions(into: registry, context: context)
        bindComputerControl(into: registry, context: context)
        CloudStartSession.bind(into: registry, context: context, reason: signedInReason)
        context.services.cloudTeam.bind(into: registry, reason: signedInReason)
        bindCreation(into: registry, context: context, reason: { cloud.unavailableReason })
        bindAccount(into: registry, context: context, reason: reason)
        bindMove(into: registry, context: context)
        bindSignInRecovery(into: registry, cloud: cloud)
        PaletteVerbActions(host: context.services).bindSecretRemove(into: registry) // before the unavailable sweep below
        CloudMachineStage.gatePowerActions(into: registry, context: context)
        // Open Desktop on a machine without a desktop: out of its menu, its run refused with why.
        ActionTargetVisibility.gate("cloudOpenDesktop", in: registry) { invocation in
            (try? machine(invocation, context)).flatMap { $0.machine.opensCarrierDesktop ? nil : CloudStrings.desktopUnavailable($0.machine.title) }
        }
        // Any catalog row added later without a handler stays covered.
        registry.bindUnavailable(registry.unboundActionIDs(in: [.cloud]), ActionFailure(message: MiscHandlerStrings.cloud))
    }

    /// Binds `id` with an availability reason and a throwing body; a thrown `not_found` stays one.
    static func bind(_ id: ActionID, _ registry: ActionRegistry, reason: @escaping @MainActor () -> String?,
                     _ body: @escaping @MainActor (ActionInvocation) throws -> Void) {
        registry.bind(id, unavailable: reason, invoke: { [weak registry] invocation in
            do { try body(invocation) } catch { registry?.refuse(thrown: error) }
        })
    }

    /// ``bind(_:_:reason:_:)`` for a Cloud action: a run naming a machine the app does not hold yet is
    /// confirmed by the machine's own record before it is refused, then runs again (``confirmingRun``).
    /// `gone`: the refusal when the record says no Cloud machine has the id (default unknownMachine).
    static func bind(_ id: ActionID, _ registry: ActionRegistry, _ context: AppActionContext, reason: @escaping @MainActor () -> String?,
                     gone: (@MainActor (String) -> String)? = nil, _ body: @escaping @MainActor (ActionInvocation) throws -> Void) {
        // action-wait-allow: a run naming a machine the app holds is the plain bind's; only a miss waits, on the network
        // (the first list, then the machine's record): nothing local can say whether that machine exists.
        registry.bind(id, unavailable: reason, invoke: { [weak registry, weak cloud = context.services.cloud] invocation in
            cloud?.machineMiss = nil
            do { try body(invocation) } catch {
                let missed = cloud?.machineMiss
                cloud?.machineMiss = nil
                guard let registry else { return }
                // The miss is this run's own (cleared before the body): a machine target, or a `machine` argument a handler checked.
                guard let missed, (error as? ActionFailure)?.isNotFound == true else { return registry.refuse(thrown: error) }
                registry.settle(confirmingRun(missed, registry, context, gone: gone, body: body, invocation), of: id, invocation)
            }
        })
    }

    /// The app's machines are whatever its last list showed: just after launch that list may not have loaded,
    /// and a list can leave out a machine that runs (2026-11-29: the app relaunched at 06:09:31Z, refused a send
    /// to a running machine as "No Cloud machine has the id" at 06:09:38Z, and the machine was still running at
    /// 06:26Z). So before refusing `id` this waits for the first list, then reads the machine's own record
    /// (``CloudService/confirmRecord(_:)``): only a platform not_found or a destroyed record answers
    /// unknownMachine, and a machine it finds runs `body` again (a refusal of that second run is the run's).
    static func confirmingRun(_ id: String, _ registry: ActionRegistry, _ context: AppActionContext, gone: (@MainActor (String) -> String)? = nil,
                              body: @escaping @MainActor (ActionInvocation) throws -> Void, _ invocation: ActionInvocation) -> ActionEffect {
        let unknown = ActionWorkFailure(refusal: .notFound, reason: gone?(id) ?? CloudStrings.unknownMachine(id))
        let services = context.services, cloud = services.cloud
        let holds = { services.machines.session(id) != nil || services.machines.cloud.contains { $0.daemon.identity?.machineResourceID?.rawValue == id } }
        return registry.trackedWorkEffect(cancellationFailure: unknown, authorize: {
            await CloudWait.firstList(loaded: { [weak cloud] in cloud?.hasLoadedCurrentMachines ?? true },
                                      signedIn: { cloud.isSignedIn }, read: { _ = await cloud.refresh() })
            if holds() { return nil }
            switch await cloud.confirmRecord(id) {
            case .live: return holds() ? nil : unknown
            case .gone: return unknown
            case .unread(let reason): return ActionWorkFailure(refusal: .unavailable, reason: reason)
            }
        }, start: { [weak registry] in
            cloud.machineMiss = nil
            do { try body(invocation) } catch { registry?.refuse(thrown: error) }
            return nil
        })
    }

    /// ``confirmingRun`` for an effect handler: `effect` runs on a session the app holds; one it does not hold
    /// is confirmed by its own record first (``CloudService/confirmedSession(_:listed:)``), so an effect never
    /// refuses a running machine the last list left out.
    static func bindConfirmingEffect(_ id: ActionID, _ registry: ActionRegistry, _ context: AppActionContext, reason: @escaping @MainActor () -> String?,
                                     _ effect: @escaping @MainActor (ActionInvocation, CloudMachineSession) -> ActionEffect) {
        registry.bindEffect(id, unavailable: reason) { [weak registry] invocation in
            let cloud = context.services.cloud
            cloud.machineMiss = nil
            do { return effect(invocation, try machine(invocation, context)) } catch {
                let missed = cloud.machineMiss
                cloud.machineMiss = nil
                guard let registry, let missed, (error as? ActionFailure)?.isNotFound == true else { return .refused(RefusalStrings.describe(error)) }
                let unknown = ActionWorkFailure(refusal: .notFound, reason: CloudStrings.unknownMachine(missed))
                let found = ConfirmedMachine()
                // action-wait-allow: only a miss waits, on the network (the first list, then the machine's record).
                return registry.trackedWorkEffect(cancellationFailure: unknown, authorize: {
                    found.session = await cloud.confirmedSession(missed)
                    return found.session == nil ? unknown : nil
                }, start: { [weak registry] in
                    guard let session = found.session, let registry else { return unknown }
                    registry.settle(effect(invocation, session), of: id, invocation)
                    return nil
                })
            }
        }
    }

    static func bindMachineCreation(into registry: ActionRegistry, context: AppActionContext, reason: @escaping @MainActor () -> String?) {
        let cloud = context.services.cloud
        let signedOutCreation = cloud.signedOutCreation
        registry.bindEffect("newCloudMachine", requires: nil, unavailable: reason) { invocation in
            let request = try CloudHandlers.newMachineRequest(invocation)
            let actionOrigin = CloudHandlers.origin(of: invocation)
            let window = invocation.allowsViewChange ? context.services.windows.active?.state : nil
            let start: @MainActor () -> ActionWorkFailure? = {
                guard cloud.isSignedIn else { return ActionWorkFailure(refusal: .unavailable, reason: CloudStrings.signInFirst) }
                if let reason = cloud.unavailableReason { return ActionWorkFailure(refusal: .unavailable, reason: reason) }
                if let window, context.services.windows.controller(for: window.id) == nil {
                    return ActionWorkFailure(refusal: .unavailable, reason: CloudStrings.createDeclined)
                }
                let start = CloudHandlerRules().ask("cloud_handler_new_machine_start", [
                    "isDefault": request.takesPlainPath, "byUser": actionOrigin == .user, "hasWindow": window != nil,
                ])?["start"] as? String
                // A person's New Cloud Machine opens a chat that runs in Cloud (New Cloud Chat), in the folder of the
                // tab it was asked from, no setup dialog: the chat's first send starts its machine.
                if start == "setup" {
                    _ = context.registry.perform("palette.newCloudChat", invocation: invocation)
                    return nil
                }
                let flow = CloudHandlers.creationFlow(context, startedByPerson: actionOrigin == .user, capCard: invocation.isPersonsOwnRun,
                                         askedBy: invocation.callerAgentSession, reveals: invocation.allowsViewChange)
                guard start == "default" else {
                    CloudHandlers.createRequested(request, flow: flow, window: window, context)
                    return nil
                }
                CloudHandlers.reportCreatedMachine(flow.start(in: window, existing: nil), context)
                return nil
            }
            guard !cloud.isSignedIn else {
                signedOutCreation.cancel()
                return registry.trackedWorkEffect(cancellationFailure: ActionWorkFailure(refusal: .unavailable, reason: CloudStrings.createDeclined), start: start)
            }
            guard actionOrigin == .user else {
                return .refused(CloudStrings.signInFirst)
            }
            let expected = signedOutCreation.reserve()
            return registry.trackedWorkEffect(cancellationFailure: ActionWorkFailure(refusal: .unavailable, reason: CloudStrings.createDeclined), authorize: {
                let authorized = await signedOutCreation.perform(expected: expected,
                    signIn: { await cloud.auth.signIn() }, resume: {})
                guard authorized, cloud.isSignedIn else {
                    return ActionWorkFailure(refusal: .unavailable, reason: CloudStrings.signInFirst)
                }
                if let reason = cloud.unavailableReason {
                    return ActionWorkFailure(refusal: .unavailable, reason: reason)
                }
                if let window, context.services.windows.controller(for: window.id) == nil {
                    return ActionWorkFailure(refusal: .unavailable, reason: CloudStrings.createDeclined)
                }
                return nil
            }, cancelAuthorization: { signedOutCreation.cancel(expected: expected) }, start: start)
        }
    }

    // MARK: Resolution

    /// The Cloud machine an invocation acts on.
    ///
    /// Only a person's own gesture in this app may mean "the machine I'm looking at" (the active
    /// window's machine, else the only one). A CLI, MCP, script, page or remote run must name
    /// its machine (`--target machine:<id>`): an agent's `cloud kill-machine --confirm true`
    /// never kills whatever machine the window happens to show.
    static func machine(_ invocation: ActionInvocation, _ context: AppActionContext) throws -> CloudMachineSession {
        let machines = context.services.machines
        let named = invocation.target.flatMap { $0.kind == .machine ? $0.id : nil }
        // The Cloud machine id (`cloud diagnostics`, `new-machine`), or the `machine_…`
        // resource id `cmux machine list` prints for a connected one.
        let found = named.flatMap { id in machines.session(id) ?? machines.cloud.first(where: { $0.daemon.identity?.machineResourceID?.rawValue == id }) }
        if let named, found == nil { context.services.cloud.machineMiss = named }
        let active = context.services.windows.active.flatMap { machines.session($0.state.machineID) }
        let lookup: [String: Any] = ["named": named as Any, "namedFound": found != nil, "byUser": origin(of: invocation) == .user,
                                     "activeFound": active != nil, "cloudCount": machines.cloud.count]
        switch try CloudHandlerRules().checked("cloud_handler_machine_pick", lookup.compacted, valueKey: "pick") as? String {
        case "named"?: if let found { return found }
        case "active"?: if let active { return active }
        case "only"?: if let only = machines.cloud.first { return only }
        default: break
        }
        throw ActionFailure(message: CloudStrings.noMachine)
    }

    /// Who started the run `invocation` belongs to. A nested perform builds its
    /// invocation with the default `user` origin, so the enclosing run's scope
    /// (``ActionRunScope``) decides: a composite action from the CLI stays the CLI's.
    static func origin(of invocation: ActionInvocation) -> ActionOrigin {
        ActionRunScope.current?.origin ?? invocation.origin
    }

    /// Whether a machine change goes: a person's own run yes; an agent's or a script's once the person allows it (CloudChangeRequest, naming the machine and what was asked; `shown` gets its dialog's id).
    static func allows(_ id: ActionID, _ invocation: ActionInvocation, _ registry: ActionRegistry, _ context: AppActionContext, shown: (@MainActor (Int) -> Void)? = nil) -> @MainActor () async -> Bool {
        CloudChangeRequest(machine: (try? machine(invocation, context))?.machine.title, arguments: invocation.arguments).asking(registry.descriptor(for: id)?.title ?? id.rawValue, person: origin(of: invocation) == .user, in: { context.services.windows.active?.window }, shown: shown)
    }

    /// The origin of a connect an invocation starts: `user` only for the
    /// user's own gesture in this app (click, menu, palette, key); the CLI,
    /// MCP, a script, another client or a page connects as `script`.
    static func connectOrigin(for invocation: ActionInvocation) -> CloudLinkOrigin {
        invocation.origin == .user ? .user : .script
    }

    /// The active cmux window (sheets attach there, never to a helper panel).
    static func window(_ context: AppActionContext) -> NSWindow? { context.services.windows.active?.window }

    /// Runs Cloud work off the action; a thrown error becomes a sheet.
    static func run(_ label: String, _ context: AppActionContext, _ work: @escaping @MainActor () async throws -> Void) {
        let logger = context.services.cloud.logger
        Task {
            do { try await work() } catch CloudMachineCreateFlow.Failure.declined {
                // The person said no in the confirmation: nothing to report.
                logger.info("\(label, privacy: .public): declined")
            } catch {
                logger.error("\(label, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                CloudPresenter.failure(error, in: window(context))
            }
        }
    }

    /// Runs a Cloud mutation while reporting completion to action.run callers.
    /// Interactive callers still receive the usual failure sheet.
    static func runTracked(_ label: String, _ context: AppActionContext, _ work: @escaping @MainActor () async throws -> Void) {
        let logger = context.services.cloud.logger
        let interactive = !context.services.registry.isCapturingRefusal
        let task: ActionWork = Task { @MainActor in
            do {
                try await work()
                return nil
            } catch {
                logger.error("\(label, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                if interactive { CloudPresenter.failure(error, in: window(context)) }
                return ActionWorkFailure(log: "\(label): \(CloudStrings.errorText(error))", reason: CloudStrings.errorText(error))
            }
        }
        context.services.registry.track(task)
    }

    /// Shows `workspaceID` in the active window (or a new one).
    static func show(_ workspaceID: String, _ context: AppActionContext) {
        let windows = context.services.windows
        if let state = windows.active?.state { windows.show(workspaceID: workspaceID, in: state) } else { windows.openWindow(workspaces: [workspaceID]) }
    }

    @MainActor static func reveal(_ surface: SurfaceID, in pane: PaneModel, workspaceID: String, _ context: AppActionContext) {
        let select: (PaneController) -> Void = { controller in
            // Through the run's view-change gate (ActionRunScope).
            controller.selectWhenReported(surface: surface)
        }
        if let controller = context.services.paneController(for: pane) {
            select(controller)
            show(workspaceID, context)
            return
        }
        show(workspaceID, context)
        Task { @MainActor in
            // concurrency-allow: the observation task is cancelled by the bounded race below
            let mounted = await withTaskGroup(of: Bool.self) { group -> Bool in
                group.addTask {
                    await waitForPaneController(pane, context)
                }
                group.addTask {
                    // wakeup-allow: one-shot mount deadline; this task is cancelled when the observation wins
                    try? await Task.sleep(for: .seconds(10))
                    return false
                }
                defer { group.cancelAll() }
                return await group.next() ?? false
            }
            if mounted, let controller = context.services.paneController(for: pane) { select(controller) }
        }
    }

    @MainActor
    private static func waitForPaneController(_ pane: PaneModel, _ context: AppActionContext) async -> Bool {
        for await ready in ObservationStream({ context.services.paneController(for: pane) != nil }) where ready {
            return true
        }
        return false
    }

    /// The machine's first workspace that no other machine also lists (``CloudMachineWorkspace``), created (with a terminal) when it has none.
    /// `skipping`: workspaces never to pick (a Cloud chat's own workspace, which a Mac tab shows in place and no window lists).
    private static func firstWorkspaceResult(on session: CloudMachineSession, _ context: AppActionContext, skipping: Set<String> = [],
                                             beforeCreate: () throws -> Void = {}) async throws -> (id: String, created: Bool) {
        let daemon = session.daemon, machines = context.services.machines
        guard daemon.connection != nil else { throw ActionFailure(message: CloudStrings.notConnected) }
        return try await CloudMachineWorkspace.first(in: daemon.store, notConnected: ActionFailure(message: CloudStrings.notConnected),
                                                     listedElsewhere: { id in skipping.contains(id) || machines.daemons.contains { $0 !== daemon && $0.store.workspace(id: id) != nil } },
                                                     beforeCreate: beforeCreate) { await context.services.windows.createWorkspace(on: daemon) }
    }

    static func firstWorkspace(on session: CloudMachineSession, _ context: AppActionContext) async throws -> String {
        try await firstWorkspaceResult(on: session, context).id
    }

    /// Open Desktop (`cloud open-desktop`): the machine's desktop in a new workspace on this Mac, in the
    /// remote view pane on its `cmux-rd` host over the carrier (`carrier dial --service desktop`), opened
    /// watching the agent with Take over in the pane's toolbar. A machine with no carrier desktop (a classic
    /// one, or one that serves none) fails here with the Cloud error, never a blank tab; the carrier refuses a teammate.
    /// `viewer` is only ever `rd`.
    @MainActor static func openDesktop(_ session: CloudMachineSession, _ context: AppActionContext, viewer: String? = nil) throws {
        guard viewer == nil || viewer == "rd" else { throw ActionFailure(message: CloudStrings.desktopUnavailable(session.machine.title)) }
        openDesktopPane(try desktopRecord(session), name: CloudStrings.desktopWorkspaceName(session.machine, chats: session.daemon.store.workspaces.compactMap(\.title)), context.services)
    }

    /// The remote view record of the machine's desktop over its carrier (`cmux-rd`), watching; a machine that serves no
    /// carrier desktop throws the Cloud error. Open Desktop and a Cloud chat's Browser (``CloudFrontedChats/openTool(_:chat:cwd:services:)``) open it.
    @MainActor static func desktopRecord(_ session: CloudMachineSession) throws -> RemoteViewTabRecord {
        guard session.machine.opensCarrierDesktop,
              let record = RemoteViewTabRecord(host: session.machineID.lowercased(), target: .virtual, mode: .view, cloudDesktop: true, cloudRd: true)
        else { throw ActionFailure(message: CloudStrings.desktopUnavailable(session.machine.title)) }
        return record
    }

    /// A remote view pane tab for `record` in a new workspace on this Mac's daemon.
    @MainActor private static func openDesktopPane(_ record: RemoteViewTabRecord, name: String, _ services: AppServices) {
        let address = record.url.absoluteString
        // The person's run scope, captured here: their approval goes on the tab this open makes.
        let scope = ActionRunScope.current, cache = services.cache
        WorkspaceHandlers.show(.browser(WorkspaceFirstBrowserTab(url: address, engine: .webkit, title: name), name: name) { _, created in
            // The approval goes on the exact tab the daemon made for this open, never on whichever
            // tab first shows the same address (#29208): until then the tab asks for Connect.
            let key = created.tabResourceID?.rawValue ?? "surface:\(created.surface.rawValue)"
            await MainActor.run { cache.personOpenedRemoteView(key, url: record.url, scope: scope) }
        }, services: services, daemon: services.machines.local)
    }

    /// The existing workspace and pane where a Cloud terminal should land.
    /// Keep the durable workspace key on the spawn request so terminals stay
    /// attached to the machine after daemon handle ids are recycled.
    /// `proceed` runs right before each workspace this creates: its throw creates nothing.
    @MainActor static func terminalAnchor(on session: CloudMachineSession, _ context: AppActionContext, skipping: Set<String> = [],
                                          proceed: () throws -> Void = {}) async throws -> (id: String, key: WorkspaceKey, pane: PaneModel) {
        let result = try await firstWorkspaceResult(on: session, context, skipping: skipping, beforeCreate: proceed)
        let id = result.id
        if let anchor = anchor(id: id, on: session) { return anchor }
        if let anchor = await mirroredAnchor(id: id, on: session) { return anchor }
        // A workspace created from a live empty tree may still be awaiting its
        // mirror; do not issue a duplicate create while that request is pending.
        guard !result.created else { throw ActionFailure(message: CloudStrings.notConnected) }
        try proceed()
        guard let created = await context.services.windows.createWorkspace(on: session.daemon) else {
            throw ActionFailure(message: CloudStrings.notConnected)
        }
        guard let anchor = await mirroredAnchor(id: created, on: session) else {
            throw ActionFailure(message: CloudStrings.notConnected)
        }
        return anchor
    }

    @MainActor static func mirroredAnchor(id: String, on session: CloudMachineSession) async -> (id: String, key: WorkspaceKey, pane: PaneModel)? {
        // concurrency-allow: the observation task exits on cancellation; this bounds a daemon mirror race
        let mirrored = await withTaskGroup(of: Bool.self) { group -> Bool in
            group.addTask { await waitForAnchor(id: id, on: session) }
            group.addTask {
                // wakeup-allow: one-shot ten-second daemon mirror deadline
                try? await Task.sleep(for: .seconds(10))
                return false
            }
            defer { group.cancelAll() }
            return await group.next() ?? false
        }
        return mirrored ? anchor(id: id, on: session) : nil
    }

    @MainActor static func anchor(id: String, on session: CloudMachineSession) -> (id: String, key: WorkspaceKey, pane: PaneModel)? {
        guard let workspace = session.daemon.store.workspaces.first(where: { $0.id == id }),
              let key = workspace.key,
              let pane = workspace.screens.first?.panes.first else { return nil }
        return (id, key, pane)
    }

    @MainActor private static func waitForAnchor(id: String, on session: CloudMachineSession) async -> Bool {
        for await ready in ObservationStream({ anchor(id: id, on: session) != nil }) where ready { return true }
        return false
    }

    /// Attaches to `session` (``CloudMachineSession/attach(origin:)``): a
    /// paused machine (cmux Cloud's idle auto-pause) resumes, and the work
    /// waits for its daemon instead of refusing with "not connected". A
    /// legacy machine with no connection reads its record again first, since
    /// the app's copy may still say running. `waitsForLink` (Open Machine, Leo 2026-11-01: "when i tried to
    /// click it this happens"): a person's gesture also waits for the link the attach started; else returns.
    static func attached(_ session: CloudMachineSession, _ invocation: ActionInvocation,
                         within limit: Duration = .seconds(300), waitsForLink: Bool = false) async throws {
        // A machine that is resuming is waited for, not refused (``requireAttachableState(_:waitingOutResume:)``).
        try await requireAttachableState(session, waitingOutResume: min(limit, CloudStartSession.connectWait))
        await session.refreshIfMaybePaused()
        try await requireAttachableState(session, waitingOutResume: min(limit, CloudStartSession.connectWait))
        session.attach(origin: connectOrigin(for: invocation))
        let daemon = session.daemon
        if waitsForLink, origin(of: invocation) == .user, !session.resuming, daemon.connection == nil, let reason = await CloudWait.linkFailure(
            within: limit, connected: { daemon.connection != nil }, failure: { session.stage.failure }, deadline: CloudStrings.notConnected) { throw ActionFailure(message: reason) }
        guard session.resuming else { return }
        _ = await CloudWait.holds(within: limit) { daemon.connection != nil || session.resumeFailure != nil }
        if let failure = session.resumeFailure { throw ActionFailure(message: failure) }
        guard daemon.connection != nil else { throw ActionFailure(message: CloudStrings.notConnected) }
    }

    /// ``attached(_:_:within:)``, then "not connected" unless the daemon
    /// answers: a live machine whose link is down refuses, as before.
    static func attachedAndConnected(_ session: CloudMachineSession, _ invocation: ActionInvocation) async throws {
        try await attached(session, invocation)
        guard session.daemon.connection != nil else { throw ActionFailure(message: CloudStrings.notConnected) }
    }

    /// Whether `session` can take an attach now: its machine is not changing and its daemon is connected.
    static func attachable(_ session: CloudMachineSession) -> Bool {
        !session.machine.shownStatus.isChanging && session.daemon.connection != nil
    }

    static func requireAttachableState(_ session: CloudMachineSession) throws {
        if let reason = CloudStrings.machineChanging(session.machine.shownStatus) { throw ActionFailure(message: reason) }
    }

    /// ``requireAttachableState(_:)`` once the machine settles (Rust's `cloud_move_settle`): a resume or pause in flight is waited out
    /// up to `limit` (ask-259986a6c4), its card told it wakes (`waking`); a paused one goes on to the attach; a delete, the deadline or `CMUX_CLOUD_SETTLE=0` refuses.
    static func requireAttachableState(_ session: CloudMachineSession, waitingOutResume limit: Duration) async throws {
        let settled = await CloudWait.settle(of: { session.machine.shownStatus }, within: limit, waking: { [weak session] in session?.waking?($0) }) { await session.refresher?(false) }
        if settled != .proceed { try requireAttachableState(session) }
    }
}

/// The session a confirming effect's record read found (``CloudHandlers/bindConfirmingEffect``), handed from its wait to its start.
@MainActor private final class ConfirmedMachine {
    var session: CloudMachineSession?
}
