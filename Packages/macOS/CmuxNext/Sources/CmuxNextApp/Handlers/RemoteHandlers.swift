import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextRemote
import CmuxNextRemoteView
import CmuxNextRemoteViewSessions
import CmuxNextServer
import CmuxNextWindowRules

/// SSH machine actions (`SSHService`). A machine is the invocation's
/// `machine:` target (a section header's context menu, CLI `--machine`,
/// matched by id, sidebar name or destination), else the machine of the
/// active window's workspace, else the only SSH machine. Connecting and
/// installing run in tasks; failures surface as a sheet in the UI and as a
/// refusal on the control socket.
enum RemoteHandlers {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        // A joined machine's menu rows (machines joined through the hub): Check, Rotate Credential, Revoke….
        MachineRowActions.bindJoinedActions(into: registry, context: context)
        // Storage on This Mac: the disk, what worktree cleanup could free and Clean up now, over this app's acpmux.
        MachineStoragePopover(source: { [weak services = context.services] in
            guard let services, let acpmux = QuitAgents.environment(services) else { return nil }
            return MachineStoragePopover.Source(report: { try await acpmux.worktreeCareReport() },
                                                clean: { try await acpmux.worktreeCareClean() },
                                                refusal: { ($0 as? AcpmuxRPCError)?.message })
        }).bind(into: registry, window: { CloudHandlers.window(context) })
        bindQuality(into: registry, context: context)
        let ssh = context.services.ssh
        let available: @MainActor () -> String? = { ssh.unavailableReason }
        // The palette collects a machine, or offers Add Machine when none is
        // known. Explicit callers still get machine()'s missing-target refusal.
        let hasMachine = available
        ssh.offerInstall = { [weak registry] session in
            // Asks through the registry's confirmation sheet (remote.install is destructive).
            _ = registry?.perform("remote.install", invocation: ActionInvocation(target: ActionTargetRef(kind: .machine, id: session.machineID)))
        }
        CloudHandlers.bind("remote.connect", registry, reason: available) { invocation in
            // A CLI/MCP run stays headless unless it explicitly requests focus;
            // capture and automation must not steal the person's active window.
            let interactive = invocation.allowsViewChange
            let connect = { (text: String) in
                let session = try ssh.connect(destination: text, session: invocation["session"]?.stringValue,
                                              binary: invocation["binary"]?.stringValue, stateDir: invocation["stateDir"]?.stringValue,
                                              offerInstall: interactive, byPerson: invocation.isPersonsRequest)
                // `--name` (server install --label): the sidebar name, as Add Machine's Name field sets it.
                if let name = invocation["name"]?.stringValue, session.host.label != name { session.host = session.host.named(name); ssh.rememberHost(session) }
                if interactive { showWhenConnected(session, context) }
            }
            if let text = invocation["destination"]?.stringValue { return try connect(text) }
            // The host as a Cmd-Shift-P step; Return runs this again with it.
            registry.ask("remote.connect", invocation, ActionArgumentAsk(argument: "destination"))
        }
        // A terminal of another machine in this pane (a mixed workspace,
        // plans/cmux-next/data-model.md 1.2b): any connected session, SSH,
        // Cloud or this Mac; the pane's own machine just gets a new tab.
        registry.bind("remote.openTerminalHere", run: { invocation in
            guard let pane = context.daemonPane(invocation) else { throw ActionFailure.invalidTarget(RefusalStrings.noPaneID(invocation.target?.id ?? "focused")) }
            guard let machine = invocation["machine"]?.targetValue?.id ?? invocation["machine"]?.stringValue,
                  let daemon = context.services.machines.daemon(machine: machine) else {
                throw ActionFailure.invalidTarget(WorkspaceVerbStrings.noMachine)
            }
            let home = context.services.daemon(for: pane)
            let cwd = invocation["cwd"]?.stringValue
            // Rex-style placement words too (`below`, `bottom`); the daemon splits right or down only (cmux-window-rules `remote`).
            let direction: SplitDirection?
            switch WindowRules().terminalHere(direction: invocation["direction"]?.stringValue, sameMachine: daemon === home, cwd: cwd != nil) {
            case .newSurface?:
                registry.perform("newSurface", invocation: ActionInvocation(target: ActionTargetRef(kind: .pane, id: pane.id), origin: invocation.origin, focusRequested: invocation.focusRequested).onMachine(home.machineID).stayingInWorkspace())
                return
            case .open(let split)?: direction = split == "right" ? .right : split == "down" ? .down : nil
            case .splitRightOrDown?, nil: throw ActionFailure(message: RemoteStrings.splitRightOrDown)
            }
            if let failure = context.services.remoteTerminals.openTerminal(on: daemon, in: pane, home: home, cwd: cwd, splitting: direction) {
                throw ActionFailure(message: failure.message)
            }
        })
        bindOpenRemote(into: registry, context: context)
        bindPortActions(into: registry, context: context, reason: hasMachine)
        CloudHandlers.bind("remote.newWorkspace", registry, reason: hasMachine) { invocation in
            let session = try machine(invocation, context)
            guard session.daemon.connection != nil else { throw ActionFailure(message: RemoteStrings.notConnected(session.host.label)) }
            let work: ActionWork = Task {
                let id: String
                do {
                    id = try await context.services.windows.createWorkspace(WorkspaceSpawn(), on: session.daemon)
                } catch {
                    // The real reason (a terminal start deadline on a slow
                    // host, a refusal), never a bare "not connected" (cx-tzlqb).
                    session.daemon.logger.error("remote new workspace failed: \(String(describing: error), privacy: .public)")
                    return ActionWorkFailure(RemoteStrings.newWorkspaceFailed(session.host.label, error))
                }
                CloudHandlers.show(id, context)
                return nil
            }
            registry.track(work)
        }
        CloudHandlers.bind("remote.reconnect", registry, reason: hasMachine) { invocation in
            ssh.reconnect(try machine(invocation, context), byPerson: invocation.isPersonsRequest)
        }
        CloudHandlers.bind("remote.disconnect", registry, reason: hasMachine) { invocation in
            ssh.disconnect(try machine(invocation, context))
        }
        // Destructive: the registry confirmed it (sheet, or `confirm: true`).
        CloudHandlers.bind("remote.install", registry, reason: hasMachine) { invocation in
            let session = try machine(invocation, context)
            let interactive = !registry.isCapturingRefusal
            let work: ActionWork = Task {
                do {
                    try await ssh.install(session)
                    return nil
                } catch {
                    if interactive { CloudPresenter.failure(error, in: CloudHandlers.window(context)) }
                    return ActionWorkFailure(log: String(describing: error), reason: CloudStrings.errorText(error))
                }
            }
            registry.track(work)
        }
        // The raw SSH or install error of a machine whose connect failed
        // (its sidebar header shows it as the tooltip, cx-zdh8).
        CloudHandlers.bind("remote.copyError", registry, reason: hasMachine) { invocation in
            let session = try machine(invocation, context)
            guard let error = RemoteStrings.sshError(session) else { throw ActionFailure(message: RemoteStrings.noSSHError(session.host.label)) }
            context.copy(error)
        }
        // No question (Lawrence 2026-10-07): a person's Forget hides the
        // machine at once and its undo toast writes it when it ends.
        CloudHandlers.bind("remote.forget", registry, reason: hasMachine) { invocation in
            let session = try machine(invocation, context)
            if invocation.origin == .user, let window = CloudHandlers.window(context) {
                return RemoteForgetUndo.forget(session, ssh: ssh, in: window)
            }
            let work: ActionWork = Task {
                await ssh.forget(session)
                return nil
            }
            registry.track(work)
        }
        // The Add Machine card (plans/cmux-next/add-machine-DESIGN.md). A destination (the CLI, MCP)
        // only fills the card: the enroll starts when the person presses Add, never from outside the
        // app alone (trust policy, the conservative default until it is decided).
        // Add Device (plans/cmux-next/add-device-DESIGN.md): the one entry; Add Machine and Add Server are its ways.
        registry.bind("device.add", run: { invocation in
            let way = invocation["way"]?.stringValue.flatMap(AddDeviceWay.init(rawValue:))
            context.services.addDevice.open(way: way, over: CloudHandlers.window(context))
        })
        CloudHandlers.bind("machine.add", registry, reason: available) { invocation in
            let card = context.services.addMachine
            card.open(destination: invocation["destination"]?.stringValue, name: invocation["name"]?.stringValue,
                      over: CloudHandlers.window(context))
        }
        // Check Machine: the same card's checklist for one SSH machine, with Fix.
        CloudHandlers.bind("machine.doctor", registry, reason: hasMachine) { invocation in
            let session = try machine(invocation, context), card = context.services.addMachine
            card.check(host: session.host.destination.description, machineID: session.machineID, over: CloudHandlers.window(context))
            registry.track(Task { await card.finished().map { ActionWorkFailure($0) } })
        }
    }

    /// The SSH machine an invocation acts on.
    static func machine(_ invocation: ActionInvocation, _ context: AppActionContext) throws -> SSHMachineSession {
        let sessions = context.services.machines.ssh
        let target = invocation.target.flatMap { $0.kind == .machine ? $0.id : nil }
        let machines = sessions.map { session in
            WindowRules.Machine(id: session.machineID, names: [session.host.label, session.host.destination.description,
                                                               session.host.destination.displayName, session.host.destination.sshArgument])
        }
        // The target's machine by id or one name, else the active window's, else the only one (cmux-window-rules `remote::machine`).
        switch WindowRules().machine(target: target, machines: machines, active: context.services.windows.active?.state.machineID) {
        case .success(let index)? where sessions.indices.contains(index): return sessions[index]
        case .failure(.unknownMachine)?: throw ActionFailure(message: RemoteStrings.unknownMachine(target ?? ""))
        default: throw ActionFailure(message: RemoteStrings.noMachine)
        }
    }

    /// After Connect from the UI or CLI: shows the machine's workspace in
    /// the active window once its tree loads (creating a new one when
    /// `createNewWorkspace` is true or when the machine has none). Keeps
    /// recovery available through retries; ends on dismissal or disconnect.
    static func showWhenConnected(_ session: SSHMachineSession, _ context: AppActionContext,
                                  createNewWorkspace: Bool = false, focus: Bool = true, caller: String? = nil) {
        session.connectPresentationTask?.cancel()
        session.connectRecovery?.stop()
        let recovery = SSHConnectRecovery(
            retry: {
                context.services.ssh.reconnect(session)
            },
            dismissed: { [weak session] in session?.connectPresentationTask?.cancel() })
        session.connectRecovery = recovery
        let daemon = session.daemon, windows = context.services.windows
        // Its place is Cmd-N's as of this request, not as of when the machine answers (the person may have switched since).
        let window = windows.active?.state.id, rule = NewWorkspacePlacements.rule(for: window, in: windows, caller: caller)
        session.connectingPlace = createNewWorkspace && NewWorkspacePlacements.mixesMachines(context.services) ? rule : nil
        let create = { () async -> String? in
            let key = WorkspaceKey.generate()
            var spawn = WorkspaceSpawn()
            (spawn.key, spawn.placesBySetting) = (key, false)
            NewWorkspacePlacements.expect(key.rawValue, in: window.flatMap { windows.controller(for: $0) == nil ? nil : $0 }, byDefault: rule, windows: windows)
            do { return try await windows.createWorkspace(spawn, on: daemon) } catch {
                windows.forgetCreate(key.rawValue)
                daemon.logger.error("remote new workspace failed: \(String(describing: error), privacy: .public)")
                return nil
            }
        }
        var requestedRecoveryWindow = false
        // task-owner: ends on loaded workspace, disconnect, dismissal, removed session, or closed window.
        session.connectPresentationTask = Task { @MainActor in
            defer { recovery.stop() }
            for await (loaded, status, failure, attemptID, hasWindow) in ObservationStream({
                (daemon.store.isLoaded && daemon.connection != nil, session.linkStatus, session.daemonFailure,
                 session.connectionAttemptID, context.services.windows.active?.window != nil)
            }) {
                guard !Task.isCancelled else { return }
                // Each change's step is Rust's (cmux-window-rules `remote::connect_step`): an old attempt's failure never reopens recovery.
                let step = WindowRules().connectStep(.init(loaded: loaded, hasWindow: hasWindow, offline: status == .offline, needsRecovery: status.needsRecovery,
                                                           failureAttempt: failure?.attemptID, currentAttempt: attemptID))
                if step?.showWorkspace == true {
                    recovery.stop()
                    let id: String? = if createNewWorkspace { await create() ?? daemon.store.workspaces.first?.id }
                        else if let first = daemon.store.workspaces.first { first.id }
                        else { await create() }
                    if focus, let id, !Task.isCancelled { CloudHandlers.show(id, context) }
                    return
                }
                guard let step, !step.end else { return }
                if step.openWindow, !requestedRecoveryWindow {
                    requestedRecoveryWindow = true
                    context.services.windows.reopenOrCreateWindow()
                }
                guard let window = CloudHandlers.window(context) else { continue }
                if step.recovery {
                    let detail = RemoteStrings.detail(session) ?? ""
                    let spec = SSHConnectRecovery.spec(title: RemoteStrings.connectFailedTitle(session.host.label),
                        detail: detail, cancel: CloudStrings.cancel,
                        retry: RemoteStrings.retry)  // retry-prompt-ok: SSH sign-in: only failures the link does not redial itself (auth, host key, install) open this; another dial repeats a failed sign-in (server lockouts count them), so the person retries once they fixed it
                    recovery.present(spec, error: RemoteStrings.sshError(session) ?? detail, in: window)
                }
            }
        }
    }
}

/// `cmux open-remote <host>` (manaflow-ai/cmux#25092): one idempotent verb that opens a persistent
/// terminal of a connected machine in a tab or a split, or focuses the one a first run made.
extension RemoteHandlers {
    static func bindOpenRemote(into registry: ActionRegistry, context: AppActionContext) {
        // action-wait-allow: the terminal is created on the remote daemon over the network, so nothing local can show before its reply.
        registry.bind("remote.openRemote", run: { invocation in
            let request: OpenRemoteRequest
            do { request = try OpenRemoteRequest(invocation) } catch let failure as OpenRemoteRequest.Failure {
                throw ActionFailure(message: message(for: failure))
            }
            guard let pane = context.daemonPane(invocation) else { throw ActionFailure.invalidTarget(RefusalStrings.noPaneID(invocation.target?.id ?? "focused")) }
            let machines = context.services.machines
            let known = machines.ssh.map { OpenRemoteMachine(id: $0.machineID, name: $0.host.label, destination: $0.host.destination.description) }
            guard let match = OpenRemoteMachine.match(request.host, in: known) else {
                throw ActionFailure.notFound(RemoteStrings.openRemoteHostNotFound(request.host))
            }
            guard let daemon = machines.daemon(machine: match.id), let session = daemon.identity?.sessionID else {
                throw ActionFailure(message: WorkspaceVerbStrings.machineNotConnected)
            }
            let home = context.services.daemon(for: pane)
            let title = RemoteStrings.terminalOn(context.services.remoteTerminals.sessionName(of: daemon))
            // Idempotent: the tab a first run made, anywhere in the home's workspaces.
            let existing = home.store.workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).first {
                $0.kind == .remoteTerminal && $0.remote?.sessionID == session
                    && request.matchesTab(name: $0.name, title: $0.displayTitle, defaultTitle: title)
            }
            if let existing {
                if request.focus {
                    registry.perform("tab.focus", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: existing.id), origin: invocation.origin))
                }
                return
            }
            let direction: SplitDirection? = switch request.placement {
            case .tab: nil
            case .right: .right
            case .down: .down
            }
            if let failure = context.services.remoteTerminals.openTerminal(
                on: daemon, in: pane, home: home, cwd: request.cwd, splitting: direction, name: request.attach ?? request.name,
                command: request.cmd, ratio: request.ratio, keepFocus: !request.focus
            ) {
                throw ActionFailure(message: failure.message)
            }
        })
    }

    private static func message(for failure: OpenRemoteRequest.Failure) -> String {
        switch failure {
        case .missingHost: RemoteStrings.noMachine
        case .unsupportedSplit: RemoteStrings.splitRightOrDown
        case .badRatio(let text): RemoteStrings.openRemoteBadRatio(text)
        }
    }
}

/// Set Screen Sharing Quality… (`remote.setQuality`): a remote desktop tab's quality preset. The
/// session toolbar's Quality menu runs this action on its own tab (`RemoteViewPageTab.onPickQuality`),
/// so the menu and the palette run one handler; the palette offers it while a remote desktop
/// session is the focused tab.
extension RemoteHandlers {
    static func bindQuality(into registry: ActionRegistry, context: AppActionContext) {
        registry.bindEffect("remote.setQuality", effect: { invocation in
            guard let page = remoteDesktop(invocation, context) else { return .refused(RemoteDesktopPane.noSessionReason) }
            guard let preset = invocation["quality"]?.stringValue.flatMap(RemoteQualityPreset.init(rawValue:)) else { return .done }
            page.selectQuality(preset)
            return .done
        })
        ActionTargetVisibility.gate("remote.setQuality", in: registry) { remoteDesktop($0, context) == nil ? RemoteDesktopPane.noSessionReason : nil }
    }

    /// The invocation's tab (the toolbar's own), else the focused pane's, when it streams a remote desktop session.
    static func remoteDesktop(_ invocation: ActionInvocation, _ context: AppActionContext) -> RemoteViewPageTab? {
        guard let page = (try? context.page(invocation))?.tab as? RemoteViewPageTab, page.streams else { return nil }
        return page
    }
}
