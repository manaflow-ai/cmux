import AppKit
import CmuxNextActions; import CmuxNextAgentPane
import CmuxNextBridge; import CmuxNextCloud
import CmuxNextCloudPlace; import CmuxNextCloudUI
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextSettings; import CmuxNextWorkspaceRepair
import Foundation

/// Move to Cloud (cmuxterm-hq#1874 slice 3): the one action behind the palette's
/// "Move to Cloud", the tab and chat right-click menus and `cmux cloud move`.
/// For a chat tab of this Mac it takes the named Cloud machine, else makes a new
/// one (never another of the person's machines), copies the chat's folder there
/// (`cmux link seed push`), moves the chat (`cmux link agent move`), and shows
/// it on that machine: a Cloud workspace whose only tab is the chat, bound to
/// the moved session through the machine's store, so the tab attaches through
/// that machine and carries its badge, in place of this Mac's tab (``open``),
/// which closes with its chat.
///
/// The chat keeps its session, history, draft and queue, not its tab id: a tab
/// lives in exactly one machine's store, which mints its ids, and a chat on a
/// machine attaches by a tab of that machine's own store
/// (`agent-session-attach` names a surface of the daemon's store).
///
/// Progress and failures are toasts on the window, never a sheet. A stopped
/// move leaves this Mac's tab and a retry (``CloudMoveRetries``), which the
/// toast's Retry and running the action again on that tab both use. A move
/// that may not have finished runs again on the same machine (a second sync
/// writes only changes, and a rerun of the move resolves an unresolved one
/// first). A move that committed only opens its tab on the machine, never
/// syncs or moves again. Bring Back Local is the reverse (``CloudBringBack``);
/// a committed move is recorded for it (``CloudMovedChats``).
@MainActor
struct CloudMove {
    static let action: ActionID = "cloudMove"
    let services: AppServices

    /// Why a move stopped, as the toast and the CLI say it.
    typealias Failure = CloudMoveFailure

    /// The tab and chat menus' Cloud rows to hide: Move to Cloud unless the tab is a chat that
    /// does not already run on another machine, and Bring Back Local unless a move from this Mac
    /// put it there (``CloudBringBack/hiddenMenuItems(_:movedChats:)``).
    static func hiddenMenuItems(_ tab: TabModel?) -> Set<ActionID> { hiddenMenuItems(tab?.agentSession) }

    static func hiddenMenuItems(_ record: AgentSessionRef?) -> Set<ActionID> {
        let back = CloudBringBack.hiddenMenuItems(record, movedChats: CloudMovedChats.app)
            .union(CloudTransferLocal.hiddenMenuItems(record, movedChats: CloudMovedChats.app))
        guard let record, !record.host.hasPrefix(MachineRegistry.registryHostPrefix) else { return back.union([action]) }
        return back
    }

    /// Why the invocation's tab cannot move (its menu rows disabled with it, every run refused); nil when a Retry only reopens it.
    func refusal(_ invocation: ActionInvocation, context: AppActionContext) -> String? {
        // An agent's run names its own chat, not the focused tab: its ask checks that chat (``CloudMoveAsks``).
        guard !CloudMoveAsks.isAgent(invocation), let (tab, _) = context.daemonTab(invocation), let reason = Self.refusal(tab, services) else { return nil }
        if case .show = services.cloud.moveRetries[tab.id] { return nil } // read only on a refusal: a defaults read per menu validation
        return reason
    }

    private static func refusal(_ tab: TabModel, _ services: AppServices) -> String? {
        guard let record = tab.agentSession else { return CloudMoveStrings.notAChat }
        guard services.machines.daemon(forTab: tab).isLocal, !record.host.hasPrefix(ChiefHomeAcpmux.hostPrefix),
              !record.host.hasPrefix(MachineRegistry.registryHostPrefix) else { return CloudMoveStrings.alreadyRemote }
        return session(tab, services) == nil ? CloudMoveStrings.noSession : nil
    }

    private static func session(_ tab: TabModel, _ services: AppServices) -> String? {
        services.agentTabs.sessions[services.agentTabs.tabKey(tab.id, machine: services.machines.daemon(forTab: tab).machineID)] ?? tab.agentSession?.session
    }

    /// Starts the move of the invocation's chat tab. Throws, before anything
    /// moves, when the tab is not a chat of this Mac with a session.
    func start(_ invocation: ActionInvocation, context: AppActionContext) throws {
        guard let (tab, pane) = context.daemonTab(invocation) else { return }
        let retries = services.cloud.moveRetries
        var left = retries[tab.id]
        // Kept across launches: any uncommitted rerun's pin (move, ask first, Update Machine) to a machine gone from
        // the signed-in account's list would refuse every move of this tab, so it goes, as does a retry of a non-chat.
        if let machineID = left?.machineID, services.cloud.hasLoadedCurrentMachines, services.machines.session(machineID) == nil { left = nil }
        if tab.agentSession == nil { left = nil }
        if left != retries[tab.id] { retries[tab.id] = left }
        if case .show(let shown) = left { return perform(tab: tab, invocation: invocation, session: shown.session) { try await reshow(shown, tab: tab, invocation: invocation, progress: $0) } }
        if let reason = Self.refusal(tab, services) { throw ActionFailure(message: reason) }
        guard let record = tab.agentSession, let session = Self.session(tab, services) else { return }
        guard let binary = services.cloud.move.cli else { throw ActionFailure(message: CloudStrings.noClient) }
        var invocation = invocation
        // A person's Retry pinned to a machine since deleted drops the pin, as a kept pin does above.
        if invocation.origin == .user, services.cloud.hasLoadedCurrentMachines, let pinned = invocation["machine"]?.stringValue,
           services.machines.session(pinned) == nil {
            invocation.arguments["machine"] = nil
        }
        // An unresolved move finishes on the machine it started on.
        if let machineID = left?.machineID, invocation["machine"] == nil { invocation.arguments["machine"] = .string(machineID) }
        let cli = CloudMoveCLI(binary: binary, timeout: services.cloud.move.timeout); if invocation["machine"] == nil { CloudStartChat.warmSpare(services) } // a create comes next and claims the spare: warmed now, as a start warms before its create, so the platform resumes it beside this move's folder read and create, not after the claim (machine stage 15.7-20.4 s, 2026-12-04)
        perform(tab: tab, invocation: invocation, session: session) { [invocation] progress in
            try await Self.updatingFirst(invocation) { invocation in
                try await run(tab: tab, in: pane, record: record, session: session, cli: cli, invocation: invocation, progress: progress)
            }
        }
    }

    /// Runs `body` with `invocation`. When the person started it in this app and it stopped on a
    /// machine whose cmux is too old (a stop whose Retry is "Update Machine"), it runs once more as
    /// that button would: the machine is updated first (``CloudMachineUpdate``), then the chat moves,
    /// with no stop for the person to clear. A run from the CLI, MCP, a script or an agent never
    /// updates a machine: it stops with the button, as before.
    static func updatingFirst(_ invocation: ActionInvocation, _ body: (ActionInvocation) async throws -> String) async throws -> String {
        do {
            return try await body(invocation)
        } catch let failure as Failure {
            guard invocation.origin == .user, !CloudMachineUpdate.requested(invocation),
                  case .update(let machineID)? = failure.retry else { throw failure }
            var again = invocation
            again.arguments[CloudMachineUpdate.argument] = .bool(true)
            again.arguments["machine"] = .string(machineID)
            return try await body(again)
        }
    }

    /// Runs `body` (which returns the machine's name) behind the toasts, the working one saying the step and
    /// about how long is left (``CloudMoveProgress``). A stop records its retry for `tab` and offers it; success clears it.
    private func perform(tab: TabModel, invocation: ActionInvocation, session: String?, _ body: @escaping @MainActor (CloudMoveProgress) async throws -> String) {
        let toastID = "cloud-move-" + tab.id
        let tabID = tab.id
        let retries = services.cloud.moveRetries
        // An agent's ask in the chat shows the move on its card (``CloudMoveAsks``): then the card
        // alone says its progress and failure, never a toast as well. Success still toasts, since
        // the card goes when the chat moved.
        let asks = services.cloud.moveAsks
        let carded = asks.hasCard(tabID)
        // No working toast and no success toast: the move's state shows in Session Info only (its place line, from
        // `place.move`), and only a stop toasts, with its Retry.
        // Leo, 2026-12-04: "why do we show all this in progress stuff? we dont need them we just need it to work fast ...
        // let's have only the context menu selection thing and put it in session info only". A failure toast an earlier
        // move left up (with its Retry) goes.
        CmuxToastCenter.shared.close(id: toastID)
        asks.moveStarted(tabID, services: services)
        let progress = CloudMoveProgress(.move) { _ in }
        services.cloud.chatMoves.begin(tab, of: services.machines.daemon(forTab: tab).store, to: invocation["machine"]?.stringValue, progress: progress)
        let place = services.cloud.place
        let work: ActionWork = Task { @MainActor [services] in
            defer { place.finished(session) }
            defer { progress.end() }
            do {
                _ = try await body(progress)
                retries[tabID] = nil
                services.cloud.chatMoves.landed(tab: tabID) // its row stays on the machine until the chat's own row is there
                place.live(session)
                asks.moveEnded(tabID, failure: nil, services: services)
                return nil
            } catch {
                // Cancel stopped it (the reducer's Cancelled): the chat stays, with no failure and no Retry.
                if place.wasCancelled(session) {
                    retries[tabID] = nil
                    CmuxToastCenter.shared.close(id: toastID)
                    asks.moveEnded(tabID, failure: nil, services: services)
                    return nil
                }
                let failure = stopped(error, tab: tabID, toast: carded ? nil : toastID, invocation: invocation)
                place.failed(session, reason: failure.message)
                asks.moveEnded(tabID, failure: failure.message, services: services)
                return failure
            }
        }
        place.onCancel(session) { work.cancel() }
        services.registry.track(work)
    }

    /// A stop: records what Retry does for tab `tabID` and offers it on the toast (none when
    /// `toastID` is nil: the chat's card says it, and any move toast still up closes).
    private func stopped(_ error: any Error, tab tabID: String, toast toastID: String?, invocation: ActionInvocation) -> ActionWorkFailure {
        // Any other error keeps the Retry a stop saved before (a move pinned to its machine).
        let failure = (error as? Failure) ?? Failure(message: (error as? ActionFailure)?.message ?? CloudMoveStrings.moveFailed(CloudStrings.errorText(error)),
                                                     retry: services.cloud.moveRetries[tabID])
        services.cloud.logger.error("cloud move failed: \(failure.message, privacy: .public)")
        services.cloud.moveRetries[tabID] = failure.retry
        var retry: (@MainActor () -> Void)?
        if let next = failure.retry {
            var arguments = invocation.arguments
            arguments[CloudMachineUpdate.argument] = nil
            if let machineID = next.machineID { arguments["machine"] = .string(machineID) }
            if case .update = next { arguments[CloudMachineUpdate.argument] = .bool(true) }
            let registry = services.registry
            let again = ActionInvocation(target: ActionTargetRef(kind: .tab, id: tabID), arguments: arguments, origin: .user)
            retry = { _ = registry.perform(Self.action, invocation: again) }
        } else if !(error is Failure), !(error is ActionFailure) { // an unexpected error (no network): Retry runs the move again
            let registry = services.registry, again = ActionInvocation(target: invocation.target, arguments: invocation.arguments, origin: .user)
            retry = { _ = registry.perform(Self.action, invocation: again) }
        }
        var title = CloudMoveStrings.retry  // retry-prompt-ok: moving a chat copies its files and may pick or make a paid Cloud machine; the person retries or lets the toast go
        if case .update = failure.retry { title = CloudMachineUpdateStrings.button }
        if let toastID { Self.toast(services, toastID, failure.message, duration: .seconds(retry == nil ? 12 : 60), retry: retry, retryTitle: title) }
        // The card says the failure: a toast the move's machine update left up goes.
        else { CmuxToastCenter.shared.close(id: "cloud-move-" + tabID) }
        return ActionWorkFailure(failure.message)
    }

    /// The move, after the synchronous checks. Returns the machine's name.
    private func run(tab: TabModel, in pane: PaneModel, record: AgentSessionRef, session: String, cli: CloudMoveCLI,
                     invocation: ActionInvocation, progress: CloudMoveProgress) async throws -> String {
        let workspace = services.machines.local.store.workspace(containing: pane.handle)
        let place = services.cloud.place
        var cargo = CloudPlaceFlows.Cargo.read(tab: tab, session: session, services: services, invocation: invocation)
        cargo.dirtyFiles = await CloudPlaceFlows.dirtyFiles(in: tab.cwd)
        place.begin(session: session, toCloud: true, trigger: invocation["trigger"]?.stringValue, from: CloudPlaceFlows.thisMac, to: "", cargo: cargo)
        guard let chat = try await chatFolder(tab: tab, workspace: workspace, session: session, invocation: invocation),
              let folder = CloudMoveFolder(chat: chat) else { throw Failure(message: CloudMoveStrings.noFolder) }
        guard !folder.isTooBroad else { throw Failure(message: CloudMoveStrings.homeFolder) }
        progress.enter(.folder) // Session Info names a step from here on
        // No folder walk: the push projects it (seed_cli.rs project_first); the old preflight listed all of it for nothing (15.7 s, 2026-12-03).
        try place.advance(session, "machine")
        let machine = try await self.machine(invocation, folder: folder.root, progress: progress) { await CloudChatPick(work: services.work).read(folder: chat, tab: tab) }
        services.cloud.chatMoves.reach(tab: tab.id, machine: machine.machineID) // its sidebar row goes there now
        let name = machine.machine.title, again = CloudMoveRetries.Retry.move(machineID: machine.machineID)
        place.target(session, to: name)
        // From here the chat may move to this machine: a quit or a crash before the move ends
        // leaves Retry pinned to it, and the relaunched app finishes the move there.
        services.cloud.moveRetries[tab.id] = again
        guard let machineSocket = await machine.daemon.connection?.endpoint?.socketPath,
              let localSocket = await services.daemon.connection?.endpoint?.socketPath else {
            throw Failure(message: CloudMoveStrings.notConnected(name), retry: again)
        }
        let owner = await Self.ownerAnswer(machine) // first, the machine's refusal before any update, copy or freeze (Leo's 40+ s, 2026-12-03)
        let harness = try await cli.askBeforeMove(from: localSocket, surface: tab.surface.rawValue, to: machineSocket, vmKind: owner.vmKind).check(services.agentTabs.cloudCredentials, machine: machine.machineID, harness: services.agentTabs.harness(ofTab: tab.id, machine: services.machines.daemon(forTab: tab).machineID) ?? record.harness)
        // Only the person's move updates the machine first: their "Update Machine", or a too-old machine (``updatingFirst(_:_:)``).
        if CloudMachineUpdate.requested(invocation) {
            // No update toast: the move's state shows in Session Info only (``perform``).
            progress.hold()
            try await CloudMachineUpdate.run(services, name: name, socket: machineSocket, cli: cli, toast: nil,
                                             retry: .update(machineID: machine.machineID))
        }
        try place.advance(session, "sync")
        progress.enter(.copy, name: name)
        let carry = (CloudNewWorkspaceSetting.useMyGitHubLogin(services.settings), services.cloud.machineAPI, machine.machineID, CloudNewWorkspaceSetting.useMyGitHubLoginPolicyOff(services.settings)); async let carryGitHub: Void = { _ = await carry.1.carryGitHubLogin(carry.2, if: carry.0, policyOff: carry.3) }()
        let remote = try await sync(folder, to: machineSocket, machine: name, cli: cli, retry: again, progress: progress)
        try place.advance(session, "freeze") // the CLI's answer names no phases: freeze before the move, commit after it
        let credentials = services.agentTabs.cloudCredentials
        let credential: CloudAgentCredential?
        do { credential = try await credentials?.moveCredential(vmKind: owner.vmKind, chat: session, machine: machine.machineID, harness: harness) }
        catch CloudAgentCredentials.Failure.refused(reason: "connections.move_unsupported") { throw Failure(message: CloudMoveStrings.loginUnsupported, retry: again) }
        catch { throw Failure(message: CloudMoveStrings.loginFailed(name, CloudStrings.errorText(error)), retry: again) }
        progress.enter(.agent, name: name)
        place.step(session, "carry")
        let moved: CloudMoveCLI.Answer
        do {
            let sync = CloudMoveCLI.FrozenSync(pull: false, socket: machineSocket, local: folder.root, remote: remote.folder)
            moved = try await cli.agentMove(from: localSocket, surface: tab.surface.rawValue, to: machineSocket, cwd: remote.chat, sync: sync,
                                            vmKind: owner.vmKind, toPID: owner.toPID, login: credential,
                                            loginConnection: credential.flatMap { $0.kind == "claude-token" || $0.kind == "api-key" ? credentials?.credentialBinding($0) : nil },
                                            loginSocket: credential == nil ? nil : QuitAgents.environment(services)?.socketPath)
        } catch {
            // Timed out or didn't run to its answer: the move may have committed, and a rerun resolves it.
            services.cloud.logger.error("cloud move: link agent move: \(String(describing: error), privacy: .public)")
            throw Failure(message: CloudMoveStrings.unresolved, retry: again)
        }
        guard moved.ok, let movedSession = moved.sessionID else { throw CloudMoveFailure.moving(moved, machine: name, retry: again) }
        place.step(session, "commit", kept: ("carry", moved.phases))
        if credential?.kind == "claude-token" || credential?.kind == "api-key" { credentials?.credentialConnectionsChanged() }
        if let host = AgentTabStore.registryHost(of: machine.daemon) {
            let local = folder.subpath.isEmpty ? folder.root : folder.root + "/" + folder.subpath
            services.cloud.movedChats.record(CloudMovedChats.Entry(machineID: machine.machineID, host: host, session: movedSession, harness: harness,
                                                                   localRoot: folder.root, localChat: local, remoteFolder: remote.folder,
                                                                   remoteChat: remote.chat, name: Self.movedName(workspace, folder: chat)))
            services.cloud.place.forgetMachine(of: session) // the ledger names its machine now
            services.cloud.accessAsks.start(services: services)
        }
        let shown = CloudMoveRetries.Shown(session: movedSession, harness: harness, machineID: machine.machineID, folder: remote.chat,
                                           name: Self.movedName(workspace, folder: chat), key: moved.transferID ?? movedSession)
        services.cloud.moveRetries[tab.id] = .show(shown); await carryGitHub
        try await finish(shown, on: machine, tab: tab, progress: progress, credential: credential)
        return name
    }

    /// A Retry of a move that committed: opens the chat's tab on its machine, nothing else.
    private func reshow(_ shown: CloudMoveRetries.Shown, tab: TabModel, invocation: ActionInvocation, progress: CloudMoveProgress) async throws -> String {
        let retry = CloudMoveRetries.Retry.show(shown)
        services.cloud.place.begin(session: shown.session, toCloud: true, trigger: invocation["trigger"]?.stringValue, from: CloudPlaceFlows.thisMac,
                                   to: services.machines.machineName(shown.machineID) ?? "", cargo: .init())
        guard let session = try await services.cloud.confirm.session(shown.machineID, unread: { Failure(message: $0, retry: retry) }) else {
            // Gone by its own record (an unread one is no deleted machine: it throws, Retry kept): deleted, so a Retry could never reach it.
            if services.cloud.hasLoadedCurrentMachines { throw Failure(message: CloudMoveStrings.machineDeleted) }
            throw Failure(message: CloudMoveStrings.noSuchMachine(shown.machineID), retry: retry)
        }
        let machine: CloudMachineSession
        do {
            machine = try await Self.connected(session, invocation)
        } catch let failure as Failure {
            throw Failure(message: failure.message, retry: retry)
        }
        try await finish(shown, on: machine, tab: tab, progress: progress)
        return machine.machine.title
    }

    /// Opens the moved chat's tab on `machine`, then closes this Mac's tab, whose chat closed with the move.
    private func finish(_ shown: CloudMoveRetries.Shown, on machine: CloudMachineSession, tab: TabModel, progress: CloudMoveProgress, credential: CloudAgentCredential? = nil) async throws {
        services.cloud.place.step(shown.session, "attach")
        progress.enter(.tab, name: machine.machine.title)
        do {
            let surface = try await Self.open(shown, host: AgentTabStore.registryHost(of: machine.daemon), hostName: machine.machine.title, on: machine.daemon,
                                repair: machine.emptyWorkspaces, mutation: "cloud-move-", leaving: tab, services: services)
            services.agentTabs.cloudCredentials?.moved(chat: shown.session, machine: machine.machineID, on: credential, surface: surface,
                                                       ownerLink: CloudMachineLinks(appLink: machine.appLink).ownerLink, endpoint: AgentTabRemoteHost.endpoint(on: machine.daemon))
        } catch {
            throw Failure(message: CloudMoveStrings.tabFailed(machine.machine.title, CloudStrings.errorText(error)), retry: .show(shown))
        }
        services.cloud.place.step(shown.session, "release")
        do {
            try await services.daemon.connection?.closeTabs([tab.surface], endTerminals: false, reason: .sessionEnd)
        } catch {
            services.cloud.logger.error("cloud move: closing the moved tab failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Syncs `folder` under the first of the machine's work roots it can write, its folder name ending in `suffix`
    /// (Move to Another Machine's machine id: this Mac keeps one push record per local and machine folder, so two
    /// machines' copies at one path would overwrite each other's). `progress` hears the copy's progress lines.
    func sync(_ folder: CloudMoveFolder, to socket: String, machine: String, cli: CloudMoveCLI, retry: CloudMoveRetries.Retry,
              suffix: String = "", progress: CloudMoveProgress? = nil) async throws -> (folder: String, chat: String) {
        let pushed: (remote: (folder: String, chat: String)?, last: CloudMoveCLI.Answer)
        do {
            pushed = try await folder.push(with: cli, roots: services.cloud.move.workRoots, socket: socket, suffix: suffix) { progress?.copied($0) }
        } catch { // Nothing moved yet, so Retry runs the move again on this machine.
            throw Failure(message: CloudMoveStrings.syncFailed(machine, CloudStrings.errorText(error)), retry: retry)
        }
        if let remote = pushed.remote { return remote }
        throw CloudMoveFailure.syncing(pushed.last, machine: machine, retry: retry)
    }

    /// The chat's folder on this Mac: the `path` argument (the CLI makes a
    /// relative one absolute in the caller's folder), the chat's own folder
    /// (its tab's, else its session's), else a chat's folder in its workspace,
    /// else a terminal's there.
    func chatFolder(tab: TabModel, workspace: WorkspaceModel?, session: String, invocation: ActionInvocation) async throws -> String? {
        if let path = invocation["path"]?.stringValue, !path.isEmpty {
            let expanded = (path as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else { throw Failure(message: CloudMoveStrings.relativePath(path)) }
            return expanded
        }
        if let cwd = tab.cwd, cwd.hasPrefix("/") { return cwd }
        let host = services.agentTabs.localSessionHost ?? services.agentTabs.host
        if let folder = try? await host.sessionFolder(sessionId: session), folder.isLocal, folder.cwd.hasPrefix("/") { return folder.cwd }
        let tabs = workspace?.screens.flatMap(\.panes).flatMap(\.tabs) ?? []
        let chats = tabs.filter { $0.agentSession != nil }
        return (chats + tabs).lazy.compactMap(\.cwd).first { $0.hasPrefix("/") }
    }

    /// The machine the chat moves to, connected, never `except` (the one it leaves); a new one is sized for the chat (`pick`)
    /// and named after the chat's repo or `folder`. `progress` says which it reaches.
    func machine(_ invocation: ActionInvocation, except: String? = nil, folder: String? = nil, progress: CloudMoveProgress? = nil,
                 pick: () async -> CloudWorkPick?) async throws -> CloudMachineSession {
        let machines = services.machines
        let named = invocation["machine"]?.targetValue?.id ?? invocation["machine"]?.stringValue
        // The machine a chat leaves is never its target (an update of it names it as the machine to rerun on).
        if let named, (named.hasPrefix("machine:") ? String(named.dropFirst("machine:".count)) : named) != except {
            let id = named.hasPrefix("machine:") ? String(named.dropFirst("machine:".count)) : named
            guard let session = try await services.cloud.confirm.session(id, unread: { Failure(message: $0, retry: .move(machineID: id)) }) else { throw Failure(message: CloudMoveStrings.noSuchMachine(id), retry: .move(machineID: id)) }
            progress?.reaching(session.machine)
            return try await Self.connected(session, invocation)
        }
        // No machine named: a new one, never one of the person's others (an old paused one may run an image the
        // carrier refuses, 409 cloud.carrier.image_unsupported, and its resume alone takes about 70 s).
        progress?.reaching(nil)
        try CloudService.refuseV1Chat() // Cloud v1 is off: Cloud is cloud-ts (2026-12-04)
        let created: CloudMachineSession
        do {
            created = try await services.cloud.createMachine(name: nil, startedByPerson: invocation.origin == .user, askedBy: invocation.callerAgentSession,
                                                             folder: folder, request: CloudChatPick.request(sizedFor: await pick()))
        } catch let error where !(error is CancellationError || error is CloudMachineCap.RunHere || error is Failure) {
            // This chat's own VM did not start: say so with its cause when known, never as a shared pool with none free.
            var upgrade = false
            if case CloudMachineCreateFlow.Failure.upgradeRequired = error { upgrade = true }
            if case CloudMachineCreateFlow.Failure.declined = error { throw error }
            let cause = CloudPlaceVMFailure.cause(of: error, signedOut: (error as? ActionFailure)?.message == CloudStrings.signInFirst, planRequired: upgrade)
            services.cloud.logger.error("cloud move: its VM did not start: \(CloudStrings.errorText(error), privacy: .public)")
            throw Failure(message: CloudMoveStrings.vmCouldNotStart(cause: cause))
        }
        return try await Self.connected(created, invocation)
    }

    /// The Cloud API's answer on the link, read now and never kept: the machine takes the chat only on
    /// `owner`. The app link's carrier has no link process (`toPID`).
    static func ownerAnswer(_ session: CloudMachineSession) async -> (vmKind: String, toPID: Int32?) {
        (await session.appLink.ownerLink == nil ? "none" : "owner", nil)
    }

    static func connected(_ session: CloudMachineSession, _ invocation: ActionInvocation) async throws -> CloudMachineSession {
        // A paused machine (idle auto-pause) resumes on this attach; a live one connects; a pause or resume in flight is
        // waited out (Rust's settle, ask-259986a6c4). A record that may be stale (paused behind the app) is read again first.
        try await CloudHandlers.requireAttachableState(session, waitingOutResume: CloudStartSession.connectWait)
        // A new machine that still binds: the app link's connect waits in the Cloud app server until it runs
        // (cloud.machine.upsert or its own read of that machine), never a list read from here.
        if session.daemon.connection == nil {
            await session.refreshIfMaybePaused()
            try await CloudHandlers.requireAttachableState(session, waitingOutResume: CloudStartSession.connectWait)
            if session.machine.status == .paused { session.attach(origin: CloudHandlers.connectOrigin(for: invocation)) } else { session.connect(origin: CloudHandlers.connectOrigin(for: invocation)) }
        }
        let up = await session.linkUp(within: CloudStartSession.connectWait)
        if let failure = session.resumeFailure { throw Failure(message: failure, retry: .move(machineID: session.machineID)) }
        guard up, session.daemon.connection != nil, AgentTabStore.registryHost(of: session.daemon) != nil else {
            throw Failure(message: CloudMoveStrings.notConnected(session.machine.title, because: session.linkEnded == nil ? nil : session.linkRefusal.reason), retry: .move(machineID: session.machineID))
        }
        return session
    }

    /// Opens a moved chat (Move to Cloud's, Bring Back Local's) on `daemon`, bound to `shown.session` through `host`: a workspace placed like Cmd-N whose only tab is the chat's (made once: `mutation` + `shown.key`), selected.
    /// No terminal first: as the first tab it took the window and `--focus` (capture baf4f76ab502); a new terminal beside the chat starts in its folder. Each window that showed `tab`, the tab the chat leaves, shows it there even for a run with no `--focus`, as focus follows a moved tab.
    /// Returns the new tab's surface on `daemon`.
    @discardableResult static func open(_ shown: CloudMoveRetries.Shown, host: String?, hostName: String?, on daemon: DaemonService, repair: EmptyWorkspaceRepair,
                     mutation: String, leaving tab: TabModel, services: AppServices) async throws -> UInt64 {
        guard let connection = daemon.connection, let host else { throw DaemonError.notConnected }
        let record = AgentSessionRef(host: host, hostName: hostName, session: shown.session, harness: shown.harness)
        let workspace = NewWorkspacePlacements.placedKey(in: services.windows)
        let created = try await WorkspaceCreation.createWithFirstTab(workspace, name: shown.name, on: connection, repair: repair) { result in
            try await connection.request(NewConversationTabRequest(agentSession: record, workspace: result.workspace,
                                                                   origin: AgentTabStore.createOrigin, mutationID: mutation + shown.key))
        }
        await drawFirst(created.tabResourceID?.rawValue ?? "surface:\(created.surface.rawValue)", on: daemon, leaving: tab, services: services) // no blank blink (c-17e4ae3662)
        let pane = services.locateTab(model: tab)?.1
        let keeping = services.windows.controllers.filter { window in pane.map { window.showsOnScreen(tab.id, in: $0) } == true }.map(\.state.id)
        if keeping.isEmpty { services.windows.reveal(workspaceID: workspace.rawValue) }
        ActionRunScope.carrying(ActionRunScope(origin: ActionRunScope.current?.origin ?? .user, allowsViewChange: true)) { keeping.forEach { services.windows.show(workspaceID: workspace.rawValue, inWindow: $0) } }
        let opened = created.tabResourceID?.rawValue ?? "surface:\(created.surface.rawValue)", first = await daemon.store.firstPane(mirroring: workspace)
        for window in services.windows.controllers { if let first { window.state.selection.select(opened, in: first.id) } }
        return created.surface.rawValue
    }

    /// The moved chat's page draws out of sight before its workspace takes the window (``AgentPaneDrawFirst``, as a Cloud start's), so the tab it leaves keeps its transcript on screen until the moved tab shows drawn, never the loading cover; a page not painted within the bound shows as it is. Austin (2026-11-28, c-17e4ae3662): "when we do a “transition” to a cloud chat it likes blinks out and then changes the chat".
    static func drawFirst(_ opened: String, on daemon: DaemonService, leaving tab: TabModel, services: AppServices) async { let tabs = services.agentTabs; guard let shown = tabs.existingView(tab.id, machine: services.machines.daemon(forTab: tab).machineID), let window = shown.window else { return }; let key = tabs.tabKey(opened, machine: daemon.machineID); let drawn = await AgentPaneDrawFirst.draw({ tabs.view(for: key.key, machine: key.machine) }, makeable: { [weak tabs] in tabs.map { $0.existingView(key.key, machine: key.machine) != nil || ($0.record(for: key) != nil && $0.host(for: key) != nil) } ?? true }, in: window, size: shown.frame.size); if drawn != .painted { services.cloud.logger.notice("cloud move: the moved chat shows before its page painted (\(drawn.rawValue, privacy: .public))") } }
    /// A moved chat's workspace name: its workspace's here, but never Home's (a machine's "Home" hid the chat): its folder's.
    static func movedName(_ workspace: WorkspaceModel?, folder: String) -> String? {
        workspace?.kind == SidebarMapping.homeKind ? (folder as NSString).lastPathComponent : workspace?.name
    }

    private func toast(_ id: String, _ message: String, duration: Duration, working: Bool = false) { Self.toast(services, id, message, duration: duration, working: working) }
    /// A run's working toast (Moving, Bringing back) never times out: its result replaces it (a fixed 10 minutes ended it mid-copy).
    static let working = CmuxToast.untilClosed

    /// A toast on the active window, with Retry when `retry` is set (Bring Back Local's too); one window at a time; `working`: a run's progress (``CmuxToast/working``).
    static func toast(_ services: AppServices, _ id: String, _ message: String, duration: Duration, retry: (@MainActor () -> Void)? = nil,
                      retryTitle: String = CloudMoveStrings.retry, working: Bool = false) {  // retry-prompt-ok: a Cloud move or bring-back retry copies files and moves the chat; the person chooses it
        guard let window = services.windows.active?.window ?? NSApp.mainWindow else { return }
        let action = retry == nil ? nil : CmuxToast.Action(title: retryTitle)
        let handle = CmuxToastCenter.shared.show(CmuxToast(id: id, message: message, action: action, duration: duration, oneWindow: true, working: working), in: window)
        handle.onAction = { retry?() }
    }
}
