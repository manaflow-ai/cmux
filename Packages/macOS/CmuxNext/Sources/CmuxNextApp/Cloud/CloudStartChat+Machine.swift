import CmuxNextAccounts
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextCloudCredentials
import CmuxNextCloudUI
import CmuxNextDaemon
import CmuxNextDaemonService
import Foundation

/// Which Cloud machine a `cloud.startChat` send runs on is cmux-tui's call (`cmux link start-chat
/// plan`, `link/start_chat_cli/pick.rs`): a new machine for chats, or a ready owner machine when
/// readiness selected that machine's Claude login. A retry of the same send stays on
/// the machine its first try took. The App lists its machines for it, makes the machine it asks
/// for, and connects (Leo, 2026-10-30: "AS MUCH RUST AS POSSIBLE INSTEAD OF SWIFT").
/// Each send is kept under the account it began in (``CloudStartCore/accountText(_:)``), and takes a machine only
/// of the list the server answered for that account (``checkAccount(_:now:listCurrent:)``).
extension CloudStartChat {
    /// The plan's request: the send's key, account and Mac workspace, who is signed in (`user`: the platform `user_…` id a machine's `created_by` names, not the Stack id,
    /// or no machine is the person's to reuse), the account's listed machines, the store's others (`stored`), and the chat's folder, environment and token flag (`access`).
    static func planRequest(key: String, account: [String?], workspace: String?, user: String?, machines: [CloudMachineSession],
                            local: String? = nil, stored: [String], environment: String? = nil, access: Bool = false, reservationKey: String? = nil, machine: String? = nil,
                            readiness: (choice: CloudSetup.Choice, machines: Set<String>), platform: String? = nil, ensureProject: Bool? = nil, size: CloudChatSize? = nil, bytes: Int64? = nil, planMax: CloudChatSize? = nil, unreachable: [String] = [], envVars: [AgentPaneCloudStartEnvVar] = [], mcpServers: [String]? = nil) -> String {
        let listed: [[String: Any]] = machines.map { session in
            let connected = session.daemon.connection != nil
            let chats = connected ? session.daemon.store.workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs)
                .filter { $0.agentSession != nil }.count : nil
            var entry = session.machine.startChatPlanEntry(connected: connected, chats: chats)
            entry["claude_ready"] = readiness.machines.contains(session.machineID)
            return entry
        }
        var request: [String: Any] = ["key": key, "account": CloudStartCore().accountText(account), "loaded": true, "machines": listed,
                                      "stored": stored, "claude_machine_login": readiness.choice == .claudeMachineLogin, "credential_on_stdin": access, "reservation_key": reservationKey, "platform": platform, "ensure_project": ensureProject, "size": size?.requested, "bytes": bytes, "plan_max": planMax?.rawValue, "unreachable": unreachable]
        for (name, value) in [("user", user), ("workspace", workspace), ("local", local), ("environment", environment), ("machine", machine)] { request[name] = value }; request.merge(CloudStartOptions.planFields(envVars: envVars, mcpServers: mcpServers)) { $1 }
        return (try? JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// Where this App kept its sends before cmux-tui did. Handed over once, so a send in flight keeps its machine and copy.
    static let keptSendsKey = "cmux.cloud.startChatDestinations"

    /// Hands the sends this App kept itself to cmux-tui, then forgets them. A failed hand-over refuses the send and keeps them.
    func importKeptSends(_ cli: CloudMoveCLI) async throws {
        guard let defaults = services.cloud.move.ledger, let data = defaults.data(forKey: Self.keptSendsKey) else { return }
        _ = try Self.checked(await cli.startChatImport(entries: String(decoding: data, as: UTF8.self)))
        defaults.removeObject(forKey: Self.keptSendsKey)
    }

    /// Refuses a send whose account changed since it began (`asked`), or whose machine list is not
    /// the server's answer for the account signed in now (`listCurrent`): after a team switch the
    /// previous team's machines stay in the store until that list lands, and the chat's folder must
    /// never be copied to one of them.
    static func checkAccount(_ asked: [String?], now: [String?], listCurrent: Bool) throws { if let refused = CloudMoveFailure.accountCheck(asked, now: now, listCurrent: listCurrent) { throw refused } }

    /// Connects the send's pinned machine or creates and pins one sized for the chat.
    func machine(for start: AgentPaneCloudStart, from origin: Origin, cli: CloudMoveCLI, invocation: ActionInvocation,
                 direct: Bool = true, unreachable: [String] = [], goneAttempt: Int = 1, pick: () async -> CloudWorkPick?) async throws -> (CloudMachineSession, CloudMoveCLI.StartChatPlan, AgentSessionAttachClient.ClaudeAuth?) {
        let (machines, cloud, account, workspace, connection) = (services.machines, services.cloud, origin.account, origin.workspace, origin.connection)
        if start.snapshot != nil, start.machine == nil { return try await machine(for: try await CloudStartOptions.restored(start, restore: { try await cloud.machineChange("cloud.snapshot.restore", $0, answers: "machine", key: $1, allow: { true }) }, refresh: { _ = await cloud.refresh() }), from: origin, cli: cli, invocation: invocation, direct: direct, unreachable: unreachable, goneAttempt: goneAttempt, pick: pick) } // the Cloud options' snapshot (CloudStartOptions)
        await CloudWait.firstList(loaded: { cloud.hasLoadedCurrentMachines }, signedIn: { cloud.isSignedIn }) { _ = await cloud.refresh() } // Rust's `list_wait`; the card shows the machine step meanwhile
        if !cloud.hasLoadedCurrentMachines, let down = CloudMoveFailure.linkDown(cloud.lastListFailure) { throw down } // the link is down, not loading: say so now, never rerun into the same wall
        try await importKeptSends(cli)
        try Self.checkAccount(account, now: cloud.account, listCurrent: cloud.hasLoadedCurrentMachines)
        var listed = cloud.listedMachineIDs
        // A pinned machine this list lacks is read by its own record before the send refuses it (``CloudMachineConfirm/session(_:listed:unread:)``; an unread one says why).
        if let id = start.machine, !listed.contains(id), try await cloud.confirm.session(id, listed: true, unread: { CloudMove.Failure(message: $0, sendAgain: true) }) != nil { listed = cloud.listedMachineIDs }
        let ensureProject = CloudStartCore().ensuresProject(account: account, platform: cloud.configuration.artifactsAPIBaseURL(), production: cloud.auth.configuration.isProductionAuth)
        let reserved = start.machine == nil && start.environment == nil && start.reservationKey != nil
        async let installRead = { @MainActor in ensureProject || reserved ? try await cloud.installIdentity.installToken() : nil }()
        async let accessRead = { @MainActor in ensureProject || reserved ? try await cloud.auth.tokens().access : nil }()
        let access = try? await accessRead, install = try await installRead
        let request = Self.planRequest(key: start.key, account: account, workspace: workspace, user: cloud.auth.platformUserID,
                                       machines: machines.cloud.filter { listed.contains($0.machineID) }, local: start.home ? nil : start.uploadRoot ?? start.cwd,
                                       stored: machines.cloud.map(\.machine).keptForPin(listed: listed), environment: start.environment, access: access != nil,
                                       reservationKey: reserved ? start.reservationKey : nil, machine: start.machine, readiness: origin.readiness, platform: cloud.configuration.artifactsAPIBaseURL()?.absoluteString, ensureProject: ensureProject, size: start.size, bytes: start.folderBytes, planMax: start.planMax, unreachable: unreachable, envVars: start.envVars, mcpServers: start.mcpServers)
        try Self.checkAccount(account, now: cloud.account, listCurrent: cloud.hasLoadedCurrentMachines)
        var plan = try Self.checked(await cli.startChatPlan(request: request, access: access, install: install))
        if let id = start.machine, plan.machine != id || !listed.contains(id) { throw CloudMove.Failure(message: CloudMoveStrings.noSuchMachine(id)) }
        timeline?.mark("machine.plan") // the list, the tokens and the plan (a reservation's claim)
        var invocation = invocation
        if let id = plan.machine, !listed.contains(id) {
            await cloud.refresh() // List a platform-reserved or project machine before attaching.
            // A remembered machine that is gone (deleted, other backend) is dropped: the send makes a new one (DEV 9fa9b1c3).
            if machines.session(id) == nil {
                cloud.logger.info("cloud start chat: the planned machine \(id, privacy: .public) is gone; making a new one")
                plan.machine = nil; plan.ensuredEnvironment = nil
                plan.createSent = false
            }
        }
        if let id = plan.machine { invocation.arguments["machine"] = .string(id) } else {
            if !plan.createSent {
                _ = try Self.checked(await cli.startChatCreateBegin(key: start.key, account: CloudStartCore().accountText(account), name: plan.newName ?? "cloud-chats", createKey: plan.createKey))
            }
            let request = CloudMachineRequest(startChatKey: plan.createKey, sizedFor: await pick(), team: plan.createTeam ?? (account.last ?? nil), size: start.size, diskMb: start.grownDiskMb, planMax: start.planMax, bytes: start.folderBytes, plan: plan, environment: start.environment, footprint: start.footprint, pick: start.requestedSize)
            try Self.checkAccount(account, now: cloud.account, listCurrent: cloud.hasLoadedCurrentMachines)
            // The account is checked again once the server answered, before the machine joins the list. The Send is the person's own gesture
            // (the pane took it, `AgentPaneHandOff`), so a fresh key goes as them, with no approval to hold and answer; its route is kept with the key.
            let created: CloudMachineSession
            do {
                created = try await cloud.createMachine(name: plan.newName, startedByPerson: invocation.origin == .user, ownCreate: plan.ownCreate(personsOwnRun: invocation.isPersonsOwnRun && ActionRunScope.isPersonsAction(), relayOnly: !direct),
                                                            request: request, onAppServerSent: { team, route in
                    _ = try Self.checked(await cli.startChatCreateSent(key: start.key, account: CloudStartCore().accountText(account), team: team, createKey: plan.createKey, route: plan.recorded(route)))
                }) {
                    try Self.checkAccount(account, now: cloud.account, listCurrent: true)
                }
            } catch let failure as CloudAppOpFailure where !Task.isCancelled && CloudStartCore().isDefinitiveRefusal(failure) {
                _ = try Self.checked(await cli.startChatCreateRefused(key: start.key, account: CloudStartCore().accountText(account), createKey: plan.createKey))
                if CloudStartCore().createMachineGoneRetries(failure, attempt: goneAttempt) { return try await machine(for: start, from: origin, cli: cli, invocation: invocation, direct: direct, unreachable: unreachable, goneAttempt: goneAttempt + 1, pick: pick) } else { throw failure } // its machine gone before it answered: the ledger's new key asks again (`cloud.machine.create`'s contract), never "no such machine in this team"
            } catch is CloudPersonCreate.Unavailable where direct && !plan.createSent && !Task.isCancelled { // the direct route refused before the op ran: the ledger gives the start a new key, which the relay takes
                _ = try Self.checked(await cli.startChatCreateRefused(key: start.key, account: CloudStartCore().accountText(account), createKey: plan.createKey))
                return try await machine(for: start, from: origin, cli: cli, invocation: invocation, direct: false, unreachable: unreachable, goneAttempt: goneAttempt, pick: pick)
            }
            invocation.arguments["machine"] = .string(created.machineID)
        }
        let id = invocation.arguments["machine"]?.stringValue, text = CloudStartCore().accountText(account)
        do { return try await cloud.startGate.entering(id ?? "") { try await cli.releasing(made: plan.madeForStart ? id : nil, key: start.key, account: text, sameAccount: { account == cloud.account }, delete: { try await cloud.deleteMachine($0) }) { // held from before its connect, so its handshake's automatic update never restarts it under the start (cmux#55519); a failed pin, attach or route deletes a machine made for this start
            // Beside the link's connect (nothing on the machine, cmux#45953): the pin, this Mac's own record, and the machine's route report whenever no spare already holds one (whose exec, 1.9-2.5 s, otherwise runs serially after connect); one that does not say the chat starts is read again after (leo: "when you press enter, the stuff should just start playing").
            let pinMachine = plan.machine == nil ? id : nil, routeMachine = id.flatMap { cloud.spareReadiness.holdsRouteReport($0) ? nil : $0 }, key = start.key
            async let pinned: Void = { @MainActor in if let pinMachine { _ = try Self.checked(await cli.startChatPin(key: key, account: text, machine: pinMachine, workspace: workspace)) } }()
            async let routeAhead: String? = { @MainActor in if let routeMachine { await CloudMachineRoute(api: cloud.machineAPI, machineID: routeMachine).report() } else { nil } }()
            let shown = machines.session(id ?? ""); shown?.waking = asker?.waking; defer { shown?.waking = nil } // the card's "Waking machine" while it settles
            let session: CloudMachineSession
            do { session = try await CloudMove(services: services).machine(invocation, pick: pick) } catch { _ = try? await pinned; _ = await routeAhead; throw error }
            try await pinned
            timeline?.mark("machine.connect")
            let machineID = session.machineID, readAhead = session.machineID == routeMachine ? await routeAhead : nil
            try Self.checkAccount(account, now: cloud.account, listCurrent: cloud.hasLoadedCurrentMachines)
            guard CloudStartCore().matchesEnvironment(start.environment, machine: session.machine, ensured: plan.ensuredEnvironment) else { throw CloudStartSessionStrings.environmentMismatch }
            session.machine = cloud.setup.machineEnvironment(session.machine, ensured: plan.ensuredEnvironment, account: account, defaults: cloud.move.ledger)
            let launchConnection = await cloud.setup.launchConnection(connection)
            let endpoint = launchConnection?.endpointCredentials == true, subscription = launchConnection?.subscriptionCredentials == true
            let capability = AgentSessionAttachClient.credentialsCapability(harness: start.harness, nativeKey: endpoint,
                                                                                      subscription: subscription)
            if endpoint {
                try await CloudOutdatedMachine.requireCapability(
                    holds: { services.agentTabs.holdsTabs(session.daemon) && session.daemon.supports(capability) },
                    lacks: { !session.daemon.supports(capability) },
                    update: { await CloudMachineUpdates.updateNow(machineID, services: services) },
                    missing: CloudMove.Failure(message: CloudMachineRoute.tooOld, retry: .move(machineID: machineID))
                )
            }
            try Self.requireEndpointHarness(launchConnection?.launchHarness, on: session, subscription: subscription)
            let (choice, refusal): (CloudSetup.Choice, CloudSetup.Refusal?) = origin.readiness.choice.claudeAuth == .team
                ? (origin.readiness.choice, nil)
                : await cloud.setup.launchReadiness(for: start.onMachine(machineID), checkMachineLogin: connection == nil)
            let machineLogin = connection == nil && choice == .claudeMachineLogin, teamRoute = connection == nil && choice.claudeAuth == .team // a team route (gateway or shared key) carries its pair with the launch (acpmux `claude_team_route`), so an unrouted machine still starts: no Set up Cloud for a gateway team (probe gui.auto_reply.signed_out)
            if connection == nil, refusal?.family == "claude" || (start.usesMachineLogin && !machineLogin) { throw CloudMachineRoute.NeedsClaudeLogin(machine: machineID) }
            if start.machine != nil || machineLogin {
                let owned = await CloudMachineLinks(appLink: session.appLink).ownerLink() != nil
                if owned && machineLogin { return (session, plan, .own) }
                if !owned, start.machine != nil { throw session.linkEnded != nil || session.daemon.connection == nil ? CloudMove.Failure(message: CloudMoveStrings.notConnected(session.machine.title, because: session.linkEnded == nil ? nil : session.linkRefusal.reason), retry: .move(machineID: machineID)) : CloudMove.Failure(message: CloudMoveStrings.noSuchMachine(machineID)) } // a link that is down (refused, old image) says why it didn't connect, never "not listed"
            }
            try await CloudMachineRoute(api: cloud.machineAPI, machineID: machineID, start: { @MainActor [invocation] in try await CloudWait.startStopped(status: { session.machine.shownStatus }, within: CloudStartSession.connectWait, read: { await session.refresher?($0) }) { do { try await session.resumer?(machineID, CloudHandlers.connectOrigin(for: invocation)) } catch where !CloudMachineRoute.keepsItsError(error) && CloudMachineCreation.proRefusal(error) == nil { throw CloudMove.Failure(message: CloudMoveStrings.moveFailed(CloudStrings.errorText(error)), retry: .move(machineID: machineID)) } }; _ = try await CloudMove.connected(session, invocation) }).prepare(serves: {
                services.agentTabs.holdsTabs(session.daemon) && (connection == nil || session.daemon.supports(capability)) && (!teamRoute || session.daemon.supports(AgentSessionAttachClient.ClaudeAuth.team.capability))
            }, carriesConnection: CloudMachineRoute.carriesRoute(connection: connection != nil, teamRoute: teamRoute),
                family: endpoint ? (start.harness ?? "claude") : CloudSetup.family(of: start.harness),
                ahead: (cloud.spareReadiness.takeRouteReport(machineID, scope: cloud.account, instance: AcpmuxRemotePersonKeys.shared.instance(machine: machineID)) ?? readAhead).flatMap { session.machine.status == .running && session.machine.pendingChange == nil ? $0 : nil },
                requiresCredentialCapability: endpoint, ownSignIn: { await cloud.setup.readClaudeMachineLogin?(machineID) == true }) { @MainActor [services] in _ = await CloudMachineUpdates.updateNow(machineID, services: services) } // checked first: updated only when it lacks what a start uses
            timeline?.mark("machine.route")
            return (session, plan, teamRoute ? .team : nil)
        } } } catch let failure as CloudMove.Failure where plan.fallsBack && start.machine == nil && failure.retry?.machineID != nil && failure.retry?.machineID == id && !Task.isCancelled { // Rust's `falls_back`: the automatic pick's reused machine (paused, stuck starting) never connected or resumed, so it plans again without it (a new one, or another of the person's)
            cloud.logger.info("cloud start chat: reused machine \(id ?? "", privacy: .public) did not connect; planning without it"); return try await machine(for: start, from: origin, cli: cli, invocation: invocation, direct: direct, unreachable: unreachable + [id ?? ""], pick: pick) }
    }

    /// A current daemon can report that an endpoint's runner is missing from this machine.
    static func requireEndpointHarness(_ harness: String?, on session: CloudMachineSession, subscription: Bool) throws {
        guard let harness, let installed = session.credentialHarnesses(subscription: subscription), !installed.contains(harness) else { return }
        let refusal = AgentRemoteStartRefusal(code: AgentRemoteStartRefusal.harnessMissingCode, machine: session.machine.title)
        throw CloudMove.Failure(message: refusal.userMessage)
    }

    static func checked<T>(_ answer: (CloudMoveCLI.Answer, T)) throws -> T { try CloudMoveStrings.checked(answer) }

    /// The chat's launch choice, set under `tabKey` before the tab exists (its agent launch reads it there, AgentTabs+RemoteStart), and its
    /// agent's early prewarm for the chat workspace `tabKey` names (answered with what its finish takes), the credential read beside the tab's creation where the copied folder's
    /// trust rides the prewarm (CloudStartTrustBeside, cmux#45953): a Send's own (``openUploaded``) and a compose's prep's (``CloudComposePrepLedger``).
    func beginPrewarm(_ choice: CloudSetup.Choice, claudeAuth: AgentSessionAttachClient.ClaudeAuth?, on machine: CloudMachineSession, cwd: String?, harness: String?,
                      model: String?, mode: String?, tabKey: String, trusted: Bool, account: [String?], log: String)
        -> (prewarm: CloudAgentPrewarm?, early: CloudStartTrustBeside.EarlyStart?, sameAccount: @MainActor @Sendable () -> Bool, read: CloudStartTrustBeside.Read) {
        services.cloud.agentCredentials.use(choice: choice, chat: tabKey, machine: machine.machineID, harness: harness, claudeAuth: claudeAuth)
        let daemon = machine.daemon
        let sameAccount: @MainActor @Sendable () -> Bool = { [services] in account == services.cloud.account }
        let read = CloudStartTrustBeside.reader(services.cloud.agentCredentials, choice: choice, machine: machine.machineID, harness: harness, model: model, sameAccount: sameAccount)
        let prewarm = CloudAgentPrewarm.served(cwd: cwd, harness: harness, model: model, mode: mode, claudeAuth: claudeAuth, supports: { daemon.supports($0) })
        let early = CloudStartTrustBeside.begin(
            prewarm, workspaceKey: CloudMachineWorkspace.chatKey(tabKey: tabKey).rawValue, trusted: trusted, supports: { daemon.supports($0) },
            endpoint: AgentTabRemoteHost.endpoint(on: daemon), ownerLink: CloudMachineLinks(appLink: machine.appLink).ownerLink,
            permissionMode: services.agentTabs.startPermissionMode(), sameAccount: sameAccount, read: { try await read(tabKey) }
        ) { [logger = services.cloud.logger] in logger.info("\(log, privacy: .public): \($0, privacy: .public)") }
        return (prewarm, early, sameAccount, read)
    }
}

/// The App's two steps of a Cloud compose's prep (``CloudComposePrepLedger``, which owns the keys, the order and what a
/// Send adopts): the folder's copy onto the reserved machine and the early agent prewarm for the Send's chat workspace.
typealias CloudComposePrep = CloudComposePrepLedger<AgentPaneCloudComposePrep>

/// A prep's copy the machine's disk cannot hold: the prep gives up and the Send copies (and asks) as before. Not nested in
/// `copy`: a type cannot nest in a function of a generic type's extension.
private struct CloudComposePrepDeclined: Error {}

extension CloudComposePrepLedger where Agent == AgentPaneCloudComposePrep {
    /// How long a prep waits for its machine's link before giving up (the Send then copies as before).
    static var connectWait: Duration { .seconds(90) }

    convenience init(services: AppServices) {
        self.init(.init(
            allowed: { [weak services] in
                services.map { !$0.registry.disabledFeatures.contains(.cloud) && $0.cloud.mayCallCloud && $0.cloud.isSignedIn } ?? false
            },
            owner: { [weak services] in services.map { String(describing: $0.cloud.account) } ?? "" },
            copy: { [weak services] job in
                guard let services else { return nil }
                return await Self.copy(job, services: services)
            },
            warm: { [weak services] job, copied, replace in
                guard let services else { return nil }
                return await Self.warm(job, copied: copied, services: services, replace: replace)
            },
            log: { [weak services] text in services?.cloud.logger.info("cloud compose prep: \(text, privacy: .public)") }
        ))
    }

    /// The page's checked intent (``AgentPaneModel/cloudComposePrep(_:composeKey:)``).
    func prepare(_ intent: AgentPaneCloudComposePrep) {
        prepare(.init(composeKey: intent.composeKey, folder: intent.folder, uploadRoot: intent.uploadRoot, agent: intent))
    }

    /// The machine's session once its link is up, or nil after ``connectWait``.
    private static func connected(_ machine: String, services: AppServices) async -> CloudMachineSession? {
        let deadline = ContinuousClock.now + Self.connectWait
        while !Task.isCancelled, ContinuousClock.now < deadline {
            if let session = services.machines.session(machine), session.daemon.connection != nil { return session }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return nil
    }

    /// The prep's copy, under its own key; nil when it could not run (the Send copies as before).
    private static func copy(_ job: Job, services: AppServices) async -> Copied? {
        guard let binary = services.cloud.move.cli else { return nil }
        let account = services.cloud.account, log = services.cloud.logger, folderPath = job.intent.folder
        guard String(describing: account) == job.owner else { return nil }
        guard let session = await Self.connected(job.machine, services: services), !Task.isCancelled, account == services.cloud.account else {
            log.info("cloud compose prep: the machine did not connect; nothing copied"); return nil
        }
        guard await CloudMoveFolder.isFolder(folderPath), let folder = CloudMoveFolder(chat: folderPath), !folder.isTooBroad else { return nil }
        var start = AgentPaneCloudStart(task: "", cwd: folderPath, key: job.copyKey)
        start.uploadRoot = job.intent.uploadRoot
        guard start.uploads(folder) else { return nil } // the pane's check, read again as the Send reads it
        do {
            let copy = try await CloudStartChat(services: services).copyFolder(
                folder, key: job.copyKey, account: account, to: session, cli: CloudMoveCLI(binary: binary, timeout: services.cloud.move.timeout),
                declined: { _ in CloudComposePrepDeclined() }, failed: { $0 }) { _ in }
            return copy.0.ok ? Copied(chat: copy.1.chat, trusted: copy.1.sourceTrusted) : nil
        } catch {
            log.info("cloud compose prep: copy not made (\(String(describing: type(of: error)), privacy: .public)); the Send copies")
            return nil
        }
    }

    /// The early agent prewarm for the chat workspace the Send will open, with the start's own launch values.
    private static func warm(_ job: Job, copied: Copied, services: AppServices, replace: @MainActor () -> Void) async -> (@MainActor () -> Void)? {
        guard let session = services.machines.session(job.machine) else { return nil }
        let intent = job.intent.agent
        var start = AgentPaneCloudStart(task: "", cwd: intent.folder, harness: intent.harness, model: intent.model, key: job.copyKey)
        (start.mode, start.effort, start.account) = (intent.mode, intent.effort, intent.account)
        let choice = await services.cloud.setup.plannerReadiness(for: start).choice
        // A chat on the machine's own Claude login starts after the Send checks that login; nothing warms for it here.
        guard choice != .claudeMachineLogin, !Task.isCancelled else { return nil }
        let claudeAuth: AgentSessionAttachClient.ClaudeAuth? = choice.connectionID == nil && choice.claudeAuth == .team ? .team : nil
        replace()
        let begun = CloudStartChat(services: services).beginPrewarm(choice, claudeAuth: claudeAuth, on: session, cwd: copied.chat, harness: intent.harness, model: intent.model,
                                                                     mode: intent.mode, tabKey: Self.tabKey(copyKey: job.copyKey), trusted: copied.trusted,
                                                                     account: services.cloud.account, log: "cloud compose prep: agent prewarm")
        guard let early = begun.early, CloudStartTrustBeside.appliesEarly(cwd: copied.chat, prewarm: begun.prewarm != nil, supports: { session.daemon.supports($0) }) else {
            begun.early?.cancel()
            services.cloud.logger.info("cloud compose prep: the machine warms no agent before its tab; the Send warms it")
            return nil
        }
        return { early.cancel() }
    }
}
