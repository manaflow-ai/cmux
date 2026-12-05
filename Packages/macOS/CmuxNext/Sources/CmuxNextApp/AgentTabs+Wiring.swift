import CmuxNextAccounts
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextChiefPetWiring
import CmuxNextCloud
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextFloating
import CmuxNextHomeEngine
import CmuxNextTabs
import enum CmuxNextLayout.ChatColumnPlacement
import struct CmuxNextLayout.MainPaneLayout
import Foundation

/// Agent chat tabs on the workspace store (cmux-tui/spec/commands.md, new-conversation-tab): the store
/// commands the tabs' view store sends, and where it looks up their records.
extension AgentTabStore {
    /// An empty workspace's New action (and a person's new workspace) opens on
    /// the New Tab page, where the kind is picked; no temporary shell appears.
    func openFirstPage(in workspace: WorkspaceModel, on daemon: DaemonService, services: AppServices) async throws -> SurfaceID? {
        try await openFirstPage(workspace: workspace.handle, cwd: NewTerminalStart.defaultFolder(on: daemon), on: daemon)
    }

    /// The same, for a workspace this app just created (not mirrored yet),
    /// starting in `cwd`. With `chat` (or its `source`, a Cloud chat start's), a chat seeded with it instead of the
    /// page (a person's New Agent Chat); `mutationID` keys the tab, so a retry under it gets the same one.
    func openFirstPage(workspace: WorkspaceHandle, cwd: String?, on daemon: DaemonService, chat: AgentPaneSeed? = nil,
                       source: AgentPaneSeedSource? = nil, mutationID: String = UUID().uuidString) async throws -> SurfaceID? {
        guard let connection = daemon.connection, let localHost, canHost(on: daemon) else { throw DaemonError.notConnected }
        // A workspace of another machine: its chat runs there (cx-k21v), never in this Mac's acpmux,
        // and it gets no New Tab page (that page runs here). Callers open a terminal there instead
        // of a first page (``opensFirstPage(on:chat:)``).
        let remote = !daemon.isLocal
        guard !remote || chat != nil || source != nil else { throw DaemonError.notConnected }
        // A chat of this Mac (an outside chat it resumes, a past chat of its list) never opens in a
        // workspace of another machine (cx-k21v).
        if remote, chat?.adopt != nil || chat?.pastChat != nil { throw AgentTabRefusal(message: RefusalStrings.agentTabMachineMismatch) }
        let record: AgentSessionRef
        if remote {
            guard let registry = Self.registryHost(of: daemon) else { throw DaemonError.notConnected }
            record = AgentSessionRef(host: registry, hostName: remoteMachineName(daemon))
        } else {
            record = AgentSessionRef(host: localHost, hostName: localHostName)
        }
        let request = NewConversationTabRequest(agentSession: record, workspace: workspace, origin: Self.createOrigin, mutationID: mutationID)
        if let source { firstChats[workspace] = source } else if var chat {
            chat.cwd = chat.cwd ?? cwd
            seedFirstChat(chat, in: workspace)
        }
        defer { firstChats[workspace] = nil; firstPageTokens[workspace] = nil }
        // One mutation id for every send: a tab the daemon made after the deadline replays.
        let response = try await DaemonConnection.retryingLateReplies(NewConversationTabRequest.command) { try await connection.request(request) }
        let key = response.tabKey
        let scoped = AgentTabKey(machine: daemon.machineID, key: key)
        if chat != nil || source != nil {
            // No view took the seed while the request ran: the tab's view takes it.
            if let seed = firstChats.removeValue(forKey: workspace) { seeds[scoped] = seed }
            track(key, in: daemon.store, machine: daemon.machineID)
            return response.surface
        }
        seeds[scoped] = AgentPaneSeedSource(AgentPaneSeed(cwd: cwd))
        let made = firstPage(cwd: cwd, token: firstPageTokens[workspace])
        // The tree listed the tab first and its view already shows the page (with this
        // workspace's token): it keeps that page, since a new one remounts the screen and drops
        // what was typed (cx-kql5h); only the actions take this folder.
        if let shown = newTabPages[scoped], let made, views[scoped]?.model.newTab != nil {
            newTabPages[scoped] = (page: shown.page, handler: made.handler)
            track(key, in: daemon.store, machine: daemon.machineID)
            return response.surface
        }
        newTabPages[scoped] = made
        // The tree can list the tab before this reply, and a pane showing it
        // then made a plain chat: it becomes the page now, unless it already has a session.
        if let view = views[scoped], let page = newTabPages[scoped]?.page {
            view.becomeNewTab(page)
            if view.model.newTab == nil { newTabPages[scoped] = nil }
        }
        track(key, in: daemon.store, machine: daemon.machineID)
        return response.surface
    }

    /// Whether a new or empty workspace of `daemon` opens with an agent tab: this Mac's opens the
    /// New Tab page; another machine's opens only a chat it asked for (its terminal otherwise).
    func opensFirstPage(on daemon: DaemonService, chat: Bool = false) -> Bool { canHost(on: daemon) && (daemon.isLocal || chat) }

    /// The chat seed of new `workspace`, held before its tab is known: the
    /// tree can list the tab before new-conversation-tab replies, and a view
    /// built then takes it (``firstChatSeed(of:in:)``).
    func seedFirstChat(_ seed: AgentPaneSeed, in workspace: WorkspaceHandle) { firstChats[workspace] = AgentPaneSeedSource(seed) }

    /// A new workspace's first New Tab page, carrying that workspace's key-hold token.
    func firstPage(cwd: String?, token: String?) -> (page: AgentPaneNewTab, handler: NewTabPageHandler)? {
        guard var made = firstPageNewTab?(cwd, nil) else { return nil }
        if let token {
            made.page.inputToken = token
            onFirstPageToken?(token)
        }
        return made
    }

    /// The key-hold token of the new workspace holding tab `key` (kept until its create returns).
    func firstPageToken(of key: String, in store: DaemonStore) -> String? {
        guard !firstPageTokens.isEmpty, let workspace = store.workspace(holdingTab: key) else { return nil }
        return firstPageTokens[workspace.handle]
    }

    /// The held seed of the new workspace holding tab `key`, taken once.
    func firstChatSeed(of key: String, in store: DaemonStore) -> AgentPaneSeedSource? {
        guard !firstChats.isEmpty, let workspace = store.workspace(holdingTab: key) else { return nil }
        return firstChats.removeValue(forKey: workspace.handle)
    }

    /// The agent tabs' view store of `services`, wired to every machine's tree and daemon.
    static func wired(to services: AppServices) -> AgentTabStore {
        let tabs = AgentTabStore(build: services.environment.build, registry: services.registry, environment: services.agentPaneEnvironment ?? ProcessInfo.processInfo.environment, showcase: services.environment.showcase,
                                 linkScheme: services.linkScheme, settings: services.settings, paneShared: AgentPaneShared(openPanel: services.openPanel, eventSources: services.personInput.sources, apps: services.apps.client, actAsMe: services.personInput.actAsMe, flickerLog: AgentPageFlickerLog.forAppRun(), focusLoss: { [weak focusLog = services.focusLog] window, detail in focusLog?.pageInputBlurred(window: window, detail: detail) }, hostMarks: services.personInput.hostMarks, computerUseState: { [weak services] in services.map { let setup = $0.onboarding.computerUseSetup; return AgentPaneComputerUseState(phase: (setup.rechecking ? .starting : setup.phase).rawValue, granted: setup.permissions.accessibility && setup.permissions.screenRecording) } }, projectPalette: { [weak services] in services?.palette }, viewerAnnotations: ViewerAnnotationRelay(chat: { [weak services] owner in services.flatMap { ChatQuoteDelivery.chat(for: owner, services: $0) } }, fallback: { [weak services] annotation in services.map { ChatQuoteDelivery(services: $0).deliver(annotation: annotation) } ?? false })),
                                 attentionTabs: services.attentionTabs,
                                 daemons: services.acpmuxDaemons, updates: services.daemonUpdates, peerApprover: services.peerApprover, secondCopy: services.environment.secondCopy)
        CloudFrontedChats.wire(tabs, services: services); tabs.onRemoteChatStarted = { [weak services] host, session, cwd, harness in // the Cloud chats Mac tabs show in place first (cmux#47677)
            guard let services else { return }
            // A moved chat's cards, and with `cloud.addFolderLive` every Cloud chat's (CloudAccessAsks).
            let moved = services.cloud.movedChats.started(host: host, session: session, remoteChat: cwd, harness: harness)
            guard moved || CloudUploads.addFolderIsOn(services) else { return }
            services.cloud.accessAsks.start(services: services)
        }
        tabs.cloudRepositoryLocal = { [weak services] in
            guard let services else { throw DaemonError.notConnected }
            return try await services.daemon.cloudRepositoryLocal()
        }
        tabs.imessage = { [weak services] action, view in
            guard let services else { return AgentPaneReply.failure(code: "unavailable", message: "unavailable") }
            return await services.imessage.respond(action, view: view)
        }
        // Where the chat runs and its move's progress, for the header's `place` (``CloudPlaceFlows``).
        // The session as every other reader takes it (the record's, else the one its page bound), and only for a chat
        // the place actions move: the same rule as ``AppServices/placeChats()``, so an SSH chat or a chat started in Cloud
        // gets no control that would answer success and move nothing.
        tabs.placeState = { [weak services, weak tabs] tab in
            guard let services, let tabs, let found = tabs.record(for: tab), let session = found.record.session ?? tabs.sessions[tab],
                  let daemon = services.machines.daemons.first(where: { $0.store === found.store }),
                  services.placeEligible(found.record, session: session, on: daemon) else { return nil }
            // Rust's blocked, slots-full and Keep Running state (``CloudPlaceFlows/controlFacts(signedIn:restoring:planId:chats:)``), off
            // unless the person turns it on (`defaults write … cmux.hybrid.blockedStates -bool YES`). Unset, `place` is what it was.
            let planId = services.cloud.isSignedIn ? tabs.cloudMachines.planReads.kept(account: services.cloud.account)?.id : nil
            let control = UserDefaults.standard.bool(forKey: "cmux.hybrid.blockedStates") ? services.cloud.place.controlFacts(signedIn: services.cloud.isSignedIn, restoring: services.cloud.auth.isRestoring, planId: planId) { services.placeChats() } : nil
            return services.cloud.place.placeJSON(session: session, onCloud: found.record.host.hasPrefix(MachineRegistry.registryHostPrefix), cloudName: found.record.hostName,
                                                  control: control, starts: services.cloud.tuiState, machine: daemon.isLocal ? nil : daemon.machineID, modes: services.settings?.snapshot.placeModes)
        }
        tabs.evacuateState = { [weak services] in services?.cloud.placeDriver?.evacuateJSON() }
        // Move to…: every Cloud machine of the account but the one the chat runs on, and this Mac for a
        // chat a move took from here (``CloudMoveTargets``). Each goes through the Cloud move actions:
        // this Mac's chat Move to Cloud on the machine named, a machine's chat Move to Another Machine
        // (``CloudBringBack``, machine to machine), and back here Bring Back Local.
        tabs.machineTargets = { [weak services, weak tabs] tab in
            guard let services, let tabs else { return [] }
            return CloudMoveTargets.targets(record: tabs.record(for: tab)?.record, machine: tab.machine, services: services)
        }
        tabs.moveAgentToMachine = { [weak tabs] tab, machine in
            guard let tabs, let registry = tabs.actionRegistry else { return false }
            let local = machine == AgentPaneMoveTarget.localID
            let invocation = ActionInvocation(target: ActionTargetRef(kind: .tab, id: tab.key),
                                               arguments: local ? [:] : ["machine": .string(machine)], origin: .user).onMachine(tab.machine)
            let onCloud = tabs.record(for: tab)?.record.host.hasPrefix(MachineRegistry.registryHostPrefix) == true
            let action = local ? CloudBringBack.action : onCloud ? CloudBringBack.toMachine : CloudMove.action
            return registry.perform(action, invocation: invocation)
        }
        tabs.launchImages = services.launchImages; services.launchImages.localMachine = { [weak services] in services?.daemon.machineID }; services.launchImages.pictures = AgentLaunchPictures { [weak services, weak tabs] in if let services, let tabs { await AgentQuitFiles.saveImages(tabs) { AgentQuitFiles.isIncognito($0, in: services) } } }
        tabs.agentAvatars = AgentAvatars(uploads: services.chiefAvatarUploads, openPanel: services.openPanel)
        tabs.chiefFace = { [weak services, weak tabs] chief in
            guard let services, let avatars = tabs?.agentAvatars else { return [:] }
            return await services.home.agentPageFace(of: chief, avatars: avatars)
        }
        tabs.mini = services.chiefPetMini
        let state = services.environment.sidebarSnapshotFile?.url.deletingLastPathComponent()
        tabs.unsentDrafts = AgentUnsentDrafts(directory: state, files: services.agentPaneStateFiles) { [weak services] in services?.daemon.machineID }
        tabs.unsentDrafts.windowOfTab = { [weak services, weak tabs] key, machine in
            let scoped = tabs?.tabKey(key, machine: machine)
            guard let services, let tabs, let scoped, let workspace = tabs.record(for: scoped)?.store.workspace(holdingTab: scoped.key) else { return nil }
            return services.windows.windowID(ofWorkspace: workspace.id)
        }
        tabs.pageChats.environments = state.map { SavedEnvironments(url: $0.appending(path: "environments.json")) }
        // The environment picker's Cloud machines: the account's, with Open and Resume (`cloudMachine.*`).
        tabs.cloudMachines.wire(services)
        services.cloud.portChanged = { [weak tabs] change in
            guard let tabs, change.isBrowserPreview else { return }
            for (key, view) in tabs.views where tabs.remoteMachineID(of: key.key, machine: key.machine) == change.machineID {
                view.cloudPreviewPortOpened(port: change.port, process: change.process, machineID: change.machineID, state: change.state.rawValue, known: change.known)
            }
        }
        tabs.remoteControl = services.iphone.remoteControl
        // The composer strip's machine dot: the sidebar header's same link state; using a machine
        // that is down runs its header's Reconnect, as `.page`: never a takeover (HQ #4877 G5).
        tabs.machineLink.state = { [weak tabs, weak services] view in
            guard let tabs, let services, let scoped = tabs.views.entries.first(where: { $0.value === view })?.key,
                  let machine = SidebarBridge.paneMachine(remote: tabs.remoteMachineID(of: scoped.key, machine: scoped.machine),
                                                          session: tabs.session(of: scoped.key, machine: scoped.machine),
                                                          peer: { services.agentLanes.links($0)?.peer ?? services.agentLanes.lane($0)?.peer },
                                                          cloudMachine: { services.machines.cloudMachineID(peer: $0) },
                                                          remembered: { CloudChatMachineMemory.shared.machine(of: $0) },
                                                          remember: { CloudChatMachineMemory.shared.remember(session: $0, machine: $1) })
            else { return nil }
            return SidebarBridge.paneLink(machine, in: services.machines)
        }
        tabs.machineLink.events.publish = { [weak services] name, payload in _ = services?.apps.controlRouter?.events.publish(name: name, category: "agent", source: "app", payload: payload) }
        tabs.machineLink.events.peerOf = { [weak services] session in services?.agentLanes.lane(session)?.peer }
        tabs.machineLink.use = { [weak services] machine in
            services.map { SidebarBridge.paneUse(machine, in: $0.machines) } ?? .stuck
        }
        tabs.machineLink.reconnect = { [weak tabs] machine in _ = tabs?.actionRegistry?.perform("machine.reconnect", invocation: ActionInvocation(target: ActionTargetRef(kind: .machine, id: machine), origin: .page)) }
        tabs.machineLink.retryEnded = { [weak services] machine in services?.machines.session(machine)?.retry(waking: false) } // never wakes a paused one (cmux#74023)
        // The composer chips and shell commands chat pages held at the last quit (every relaunch's quit).
        tabs.relaunchWake = services.relaunchWake
        // The Chief home's acpmux: the Chief host's subagent tabs attach there.
        let home = ChiefHome.resolve(tag: services.environment.tag)
        let chief = ChiefHomeAcpmux(home: home, local: tabs.host, daemons: services.acpmuxDaemons, ensureHost: { [weak services] in
            await MainActor.run { _ = services?.home.brain.ensure(asked: false) }
        }, startHost: { [weak services] in
            await MainActor.run { services?.home.brain.ensureForChat() ?? false }
        }, peerApprover: tabs.peerApprover)
        (tabs.chiefHost, tabs.chiefPaneHost) = (chief.host, chief.paneHost)
        // A subagent tab made under another Chief home of this Mac attaches there (#25262).
        // Only homes of this build's cloud space: a dev build its own, nightly never a dev build's.
        let devBuild = services.cloud.configuration.buildSpace != .nightly
        tabs.chiefHomes = ChiefHomeDirectory(parents: ChiefHomeDirectory.homeParents(of: home),
                                             admits: ChiefHomeDirectory.admission(of: home, devBuild: devBuild), work: services.work,
                                             environment: { ChiefHomeAcpmux.environment(home: $0) }) { [daemons = services.acpmuxDaemons, peerApprover = tabs.peerApprover] in
            AcpmuxHost(daemons: daemons, environment: $0, startsDaemons: $1, peerApprover: peerApprover)
        }
        tabs.localSessionHost = chief.localRouter(tabs.host)
        // A chat that home keeps opens on its own page, never the spare connected to this Mac's acpmux.
        tabs.chiefKeepsSession = { session in AcpmuxChiefSessionRouter.keeps(session: session, home: home.acpmuxHome) }
        tabs.offersTerminalSwitch = { [weak services] key in
            guard let services, let (tab, _) = services.locateTab(key.key, onMachine: key.machine) else { return false }
            return TerminalChatHandler.offersToggle(on: tab, services: services)
        }
        tabs.terminalRunsChat = { [weak services] key in
            guard let services, let (tab, _) = services.locateTab(key.key, onMachine: key.machine) else { return false }
            return TerminalChatHandler.runsInTerminal(tab, services: services)
        }
        // This Mac's stable install id (the Cloud device id): only this host attaches to its acpmux.
        tabs.blankChatHandler = { [weak services, weak tabs] key in
            guard let services, let (tab, pane) = services.locateTab(key.key, onMachine: key.machine), let controller = services.paneController(for: pane) else { return nil }
            // A chat tab has no daemon folder: its own exact folder (a shell block's Open in Terminal, cx-zld).
            let cwd = tab.cwd ?? NewTerminalStart.folder(of: tab, services: services)
            return NewTabPage.handler(services, cwd: cwd) { [weak controller, weak tabs] key, request in
                guard let controller else { return }
                NewTabPage.replace(key, with: request, cwd: request.cwd ?? cwd, in: controller, keep: tabs.map { $0.sessions[$0.tabKey(key, machine: controller.daemon.machineID)] != nil } ?? false)
            }
        }
        tabs.firstPageNewTab = { [weak services] cwd, beside in
            guard let services else { return nil }
            // A page beside a chat of another machine shows that machine's folders (cx-k21v).
            // (A chat of this Mac keeps the plain page, as before.)
            let tab = beside.flatMap { services.locateTab($0.key, onMachine: $0.machine)?.0 }.flatMap { services.machines.daemon(forTab: $0).isLocal ? nil : $0 }
            // Without the palette's actions: they fill in after the page shows (``NewTabPage/fillPaletteActions(_:)``).
            var page = NewTabPage.page(services, selected: tab, paletteActions: false)
            page.cwd = cwd ?? page.cwd
            NewTabPage.fillPaletteActions(services)
            // Keys typed since Cmd-N wait for this page's field (NewTabInputCoordinator, cx-kql5h);
            // the token comes per workspace (``firstPage(cwd:token:)``).
            let input = services.keyRouter.newTabInputCoordinator
            var handler = NewTabPage.handler(services, cwd: cwd) { [weak services] key, request in
                guard let services, let (tab, pane) = services.locateTab(key, onMachine: beside?.machine ?? services.machines.local.machineID), let controller = services.paneController(for: pane) else { return }
                NewTabPage.replace(key, with: request, cwd: request.cwd ?? tab.cwd, in: controller)
            }
            handler.inputReady = { [weak input] key, token in input?.pageReady(token, key: key) }
            return (page, handler)
        }
        tabs.onFirstPageToken = { [weak services] token in services?.keyRouter.newTabInputCoordinator.attachIncoming(token) }
        tabs.resolveLocalHost = { [weak services] in
            guard let services else { return nil }
            guard let id = try? services.cloud.localDeviceID() else { services.daemon.logger.error("agent tabs: no install id, new agent tabs are refused"); return nil }
            return AgentSessionRef.host(installID: id)
        }
        tabs.resolveFormerLocalHosts = { [weak services] in Set(services?.cloud.installIDs.backendIDs().map(AgentSessionRef.host(installID:)) ?? []) }
        tabs.openProcess = { [weak services] chat, viewer in
            guard let services else { return false }
            return AgentProcessTerminal(services: services).open(viewer, beside: chat)
        }
        tabs.syncCloudAccountActions(services: services)
        // A pane may outlive the Cloud teardown: clear its Cloud action as soon as sign-out begins.
        services.cloud.willSignOut.append { [weak tabs] in tabs?.tryAnotherApproach = nil }
        // A chat opens on the right as a link does (LinkOpener, RightColumnPlacement): a split right of
        // the chat, else one split below what is already there (a plain split's terminal included), else a tab in the lower pane.
        // A pane of another machine holds no chat of this Mac's acpmux: nothing opens there.
        tabs.openRightScoped = { [weak services] chat, session, host, reveal in
            guard let services, let (_, pane) = services.locateTab(chat.key, onMachine: chat.machine), let source = services.paneController(for: pane) else { return false }
            return services.linkOpener.open(from: source, opening: .tool) { target, placed in
                guard target.daemon.isLocal else { return false }
                return tabs.openTab(in: target, session: session, host: host, select: placed == nil) { [weak services, weak tabs] key in if let reveal { tabs?.revealTurn(reveal, in: key, machine: target.daemon.machineID) } // a reveal is on the tab before its first show, as a subagent pane's (view(for:) hands it to the page)
                    // task-owner: one creation reply; ends after tree arrival, cancellation or the mirror deadline
                    Task { [weak services, weak tabs] in
                        guard let tabs else { return }
                        await TabMirror.performWhenReached(key, in: { tabs.locateScoped(AgentTabKey(machine: target.daemon.machineID, key: $0)) }) {
                            if let placed { if let surface = services?.locateTab(key, onMachine: target.daemon.machineID)?.0.surface { placed(surface) }; return }
                            _ = tabs.actionRegistry?.perform("tab.focus", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: key), origin: .user).onMachine(target.daemon.machineID))
                        }
                    }
                }
            }
        }
        // The header's Terminal and Browser on the chat's right (Leo, 2026-10-31): a tab in the pane holding that kind,
        // else a split below, never a third column. A lone chat, Home's dock and an offline daemon keep their split's route (false).
        tabs.openCloudTerminalScoped = { [weak services] chat, cwd in
            guard let services else { return false }
            return CloudFrontedChats.openTool(.terminal, chat: chat, cwd: cwd, splitDown: true, services: services) ?? false
        }
        tabs.openToolScoped = { [weak services] chat, kind, cwd in
            guard let services else { return false }
            // A Cloud chat's Browser takes its machine's localhost and its Terminal runs there (CloudFrontedChats.openTool, cmux#55413).
            if let routed = CloudFrontedChats.openTool(kind, chat: chat, cwd: cwd, services: services) { return routed }
            guard let (_, pane) = services.locateTab(chat.key, onMachine: chat.machine), let source = services.paneController(for: pane) else { return false }
            switch ChatColumnPlacement.resolve(from: source, services: services) { case .dockChat, .besideDock: return false; case .here, .tab: if kind == .terminal, services.linkOpener.terminalSplitsAtOnce(from: source) { return false } }
            // As their splits did: a browser keeps its address bar focused through the move; with Ghostty's
            // `split-inherit-working-directory = false` (the header passes no folder) a terminal starts in the home folder.
            let start = cwd ?? NewTerminalStart.uninherited(.split, services: services, daemon: source.daemon, besides: nil)
            return services.linkOpener.open(from: source, besideChat: true, kind: kind, opening: .tool, focusing: kind == .browser ? .addressBar : .content, split: kind == .browser ? services.linkOpener.browserSplit(nil) : nil) { target, placed in
                guard kind == .browser else { guard target.daemon.connection != nil else { return false }; target.newTerminalTab(cwd: start, daemonResolvesCwd: true, placementOwner: placed != nil, then: placed); return true }
                return target.newBrowserTab(placementOwner: placed != nil, then: placed)
            }
        }
        tabs.lookupScoped = { [weak services] key in
            guard let services, let (tab, _) = services.locateTab(key.key, onMachine: key.machine), let record = tab.agentSession else { return nil }
            return (record: record, store: services.machines.daemon(forTab: tab).store)
        }
        tabs.locateScoped = { [weak services] key in
            guard let services, let (tab, pane) = services.locateTab(key.key, onMachine: key.machine) else { return nil }
            return (pane: pane.handle, daemon: services.machines.daemon(forTab: tab))
        }
        tabs.rightColumnScoped = { [weak services] key in
            guard let services, let (_, pane) = services.locateTab(key.key, onMachine: key.machine), let source = services.paneController(for: pane) else { return .init() }
            return LinkOpener.rightColumn(beside: source)
        }
        tabs.seriallyScoped = { [weak services] chat, turn in
            guard let services, let (_, pane) = services.locateTab(chat.key, onMachine: chat.machine), let source = services.paneController(for: pane) else { turn({}); return true }
            return services.linkOpener.turns.serially(beside: source.layoutPaneID, turn)
        }
        tabs.locatePaneScoped = { [weak services] chat, key in
            // The chat's own workspace only (review of the #28044 carry at d495c86e: a first match across
            // every window could take a same-keyed pane of another daemon or workspace).
            guard let services, let (_, pane) = services.locateTab(chat.key, onMachine: chat.machine), let source = services.paneController(for: pane),
                  let found = source.workspace?.paneController(key: key) else { return nil }
            return (pane: found.pane.handle, daemon: found.daemon)
        }
        // Fork to New Column Right / Left / New Row (u18673): the fork's tab moves beside the chat.
        tabs.placeForkScoped = { [weak services] key, chat, left in
            guard let services, let (_, pane) = services.locateTab(chat.key, onMachine: chat.machine), let (tab, _) = services.locateTab(key.key, onMachine: key.machine) else { return }
            let height = services.paneController(for: pane).flatMap { $0.workspace?.layoutModel.newRowHeight(below: $0.layoutPaneID) } ?? 1000
            services.daemon(for: pane).placeFork(tab.surface, beside: pane, left: left, rowHeight: height) { TabMoves.toNewColumn(tab, anchor: pane, afterColumn: $0, services: services, completion: $1) }
        }
        tabs.moveToNewWorkspace = { [weak services] key, machine, newWindow in guard let services, let (tab, _) = services.locateTab(key, onMachine: machine), TabPromotion.refusal(tab: tab, services: services) == nil else { return false }; return await TabHandlers.newWorkspaceMove(of: tab, with: [tab], newWindow: newWindow, services: services)() == nil }
        tabs.chatInAgentDockScoped = { [weak services] chat in services?.locateTab(chat.key, onMachine: chat.machine).flatMap { services?.paneController(for: $0.1) }.flatMap { $0.workspace?.layoutModel.screen(containing: $0.layoutPaneID)?.inAgentChatDock($0.layoutPaneID) } ?? false }
        tabs.holdOutbound = { [weak services] pane, daemon in daemon.store.pane(pane).flatMap { services?.paneController(for: $0) }.map { OutboundTab.begin(in: $0) } }
        tabs.selectInPaneScoped = { [weak services] key in
            guard let services, let (tab, pane) = services.locateTab(key.key, onMachine: key.machine) else { return }
            // Shown, and no keyboard focus moved: the chat keeps it (an unfocused subagent's tab, AgentBesidePlacement).
            services.paneController(for: pane)?.selectWhenReportedKeepingFocus(surface: tab.surface)
        }
        tabs.holdSplitSizing = { [weak services] pane, daemon, direction in
            guard let controller = daemon.store.pane(pane).flatMap({ services?.paneController(for: $0) }), let layout = controller.workspace?.layoutModel else { return nil }
            return layout.showSplitSizing(splitting: controller.layoutPaneID, axis: direction == .right ? .horizontal : .vertical).map { shown -> @MainActor (Bool) -> Void in { [weak layout] landed in layout?.settleSplitSizing(shown, landed: landed) } }
        }
        tabs.showSplitScoped = { [weak services] chat, key, focus in // the chat's pane: the split's provisional one has no controller yet
            guard let services, let (_, pane) = services.locateTab(chat.key, onMachine: chat.machine), let content = services.paneController(for: pane)?.workspace else { return { _ in } }
            let intent = focus ? content.beginFocusIntent() : nil
            if let intent { content.focus.expect(.tab(key), generation: intent) }
            BenchSpans.measure("split.layout") { content.applyCurrent() }
            return { [weak content] surface in if let intent { content?.expectFocus(on: surface, generation: intent) } }
        }
        tabs.openInMainPaneScoped = { [weak services] chat, focus, open, created, finished in
            guard let services, let (_, pane) = services.locateTab(chat.key, onMachine: chat.machine), let controller = services.paneController(for: pane),
                  let side = MainPaneLayout.side(from: controller, services: services) else { return nil }
            return MainPaneLayout.openAgentTab(from: controller, side: side, focus: focus, services: services, open: open,
                                         created: created, finished: finished)
        }
        // A redeemed Run attempt's terminal opens only on a Cloud machine (keyed by its provider VM
        // id) whose daemon this Mac already has connected, with the session the ticket names; never
        // on this Mac, an SSH host or a paired server. The page's ids are not verified against the
        // Run API here, so this is the boundary. The tab's own daemon stores the remote-terminal
        // reference (RemoteTerminalService.openTerminal does the same).
        tabs.runAttachScoped = { [weak services] key, request in
            let vm = request.providerVMID, tabsCapability = DaemonCapability.remoteTerminalTabs.rawValue
            guard let services, let (_, pane) = services.locateTab(key.key, onMachine: key.machine) else { throw DaemonError.notConnected }
            let home = services.machines.daemon(forPane: pane)
            guard let homeConnection = home.connection, services.machines.session(vm) != nil, let worker = services.machines.daemon(machine: vm), !worker.isLocal,
                  worker.connection != nil, let identity = worker.identity, let sessionID = identity.sessionID, identity.session == request.session else { throw DaemonError.notConnected }
            guard home.supports(tabsCapability) else { throw DaemonError.missingCapabilities([tabsCapability]) }
            let name = services.machines.machineName(vm) ?? vm
            let ref = RemoteTerminalRef(sessionID: sessionID, terminalID: TerminalID(rawValue: request.providerTerminalID), sessionName: name)
            _ = try await homeConnection.newRemoteTerminalTab(ref, in: pane.handle, title: RemoteStrings.terminalOn(name))
        }
        // A tab's git reads (Changes, file search) go to the machine whose acpmux runs its session
        // (AgentPaneHostKind): a Cloud or SSH machine's session reads its folder there (cx-d0tq).
        tabs.gitLinkScoped = { [weak services, weak tabs] key in
            guard let services else { return nil }
            guard let tabs, let (tab, _) = services.locateTab(key.key, onMachine: key.machine), let record = tab.agentSession,
                  tabs.hostKind(record, listedHere: services.machines.daemon(forTab: tab).isLocal) == .remote else { return services.agentGit.local }
            // A tab naming another machine than the one listing it reads nothing (never this Mac's folder).
            guard let daemon = try? services.machines.agentDaemon(forTab: tab) else { return nil }
            return services.agentGit.link(for: daemon)
        }
        tabs.startPermissionMode = { [weak services] in services?.settings?.chatSettings.permissionMode }
        tabs.remoteMachineName = { [weak services] daemon in
            services?.machines.machineName(daemon.machineID).flatMap(AgentMachineDisplayName.clean)
        }
        // A new chat on another machine with no folder in its seed starts in a folder of its
        // workspace there (a terminal's), never a folder of this Mac.
        tabs.remoteFolderScoped = { [weak services] key in
            guard let services, let (_, pane) = services.locateTab(key.key, onMachine: key.machine) else { return nil }
            return services.machines.daemon(forPane: pane).store.workspace(containing: pane.handle)?.firstTabFolder
        }
        tabs.remoteFoldersScoped = { [weak services] key in
            guard let services, let (tab, _) = services.locateTab(key.key, onMachine: key.machine) else { return [] }
            return services.machines.daemon(forTab: tab).store.tabFolders
        }
        tabs.remoteMachineFoldersScoped = { [weak services] key in
            guard let services, let (tab, _) = services.locateTab(key.key, onMachine: key.machine),
                  let daemon = try? services.machines.agentDaemon(forTab: tab), !daemon.isLocal,
                  daemon.supports(DaemonCapability.agentSessionFolders.rawValue) else { return [] }
            let client = AgentSessionAttachClient(surface: tab.surface.rawValue, endpoint: AgentTabRemoteHost.endpoint(on: daemon))
            let folders = (try? await client.folders().folders) ?? []
            await client.close()
            return folders
        }
        tabs.shareMachineWithMeScoped = { [weak services, weak tabs] key in
            guard let services, let session = services.machines.session(key.machine) else {
                return .refused(code: "unavailable", message: CloudShareStrings.notCloudMachine)
            }
            let socket = await services.machines.local.connection?.endpoint?.socketPath
            guard let refused = await CloudCLICall(cli: services.bundledCLI).shareChatWithMe(machine: session.machineID, signedIn: services.cloud.auth,
                                                                                             socket: socket) else {
                // The link's teammate answer moves only on a new carrier dial (each connection is one): a round trip on a fresh one before Retry reads it (#40218).
                if let (tab, _) = services.locateTab(key.key, onMachine: key.machine), let daemon = try? services.machines.agentDaemon(forTab: tab), !daemon.isLocal {
                    let client = AgentSessionAttachClient(surface: tab.surface.rawValue, endpoint: AgentTabRemoteHost.endpoint(on: daemon))
                    _ = try? await client.folders(); await client.close()
                }
                return .shared
            }
            return .refused(code: refused.code, message: refused.code == "not_signed_in" ? CloudStrings.signInFirst : refused.message)
        }
        tabs.shareOp = { [weak services] key, op, session in guard let services else { return nil }; return await AgentShareActions.pane(op, session: session, tab: key, host: services) }
        // A Cloud chat's model credential, read as the person from this Mac's acpmux (model-connections.md Revision 2).
        services.cloud.agentCredentials.read = { [weak services] id in
            guard let services, let environment = await QuitAgents.environment(services) else { throw CloudAgentCredentials.Failure.unavailable(connection: id, source: CloudAgentCredentials.Failure.Source.noReader) }
            return try await environment.connectionCredential(id: id)
        }
        services.cloud.agentCredentials.readForModel = { [weak services] id, model in
            guard let services, let environment = await QuitAgents.environment(services) else { throw CloudAgentCredentials.Failure.unavailable(connection: id, source: CloudAgentCredentials.Failure.Source.noReader) }
            return try await environment.connectionCredential(id: id, model: model)
        }
        tabs.cloudCredentials = services.cloud.agentCredentials; services.cloud.agentCredentials.setup = services.cloud.setup // a start no Cloud start chose for (the CLI's) takes Cloud first use's pick
        tabs.remoteHostScoped = { [weak services, weak tabs] key in
            guard let services, let tabs, let (tab, _) = services.locateTab(key.key, onMachine: key.machine), let record = tab.agentSession else { return nil }
            let started = record.host.hasPrefix(AgentTabRemoteStart.registryPrefix)
            let daemon: DaemonService
            do {
                daemon = try services.machines.agentDaemon(forTab: tab)
            } catch {
                return AgentTabRefusedHost(refusal: AgentRemoteStartRefusal(code: AgentRemoteStartRefusal.hostMismatchCode, machine: record.hostName ?? record.host))
            }
            let machine = record.hostName ?? services.machines.machineName(daemon.machineID) ?? daemon.machineID
            let machineID = daemon.machineID
            let session = record.session ?? tabs.sessions[tabs.resolvedKey(key)]
            guard !daemon.isLocal, daemon.supports(DaemonCapability.agentSessionAttach.rawValue), daemon.remoteEndpoint != nil else {
                // A chat this app started on that machine says what to do there; an older tab
                // recorded for another Mac keeps the "runs on" notice.
                guard started else { return nil }
                return AgentTabRefusedHost(refusal: .startUnsupported(machine: machine))
            }
            // Opening the chat or sending to it while its machine is down reconnects the machine
            // and goes on once its handshake finished, with no click.
            let endpoint = AgentTabRemoteHost.endpoint(on: daemon)
            let reconnect = tabs.machineLink.reconnecting(machine: daemon.machineID)
            var host = AgentTabRemoteHost(surface: tab.surface.rawValue, session: session, machine: machine, hostID: record.host, endpoint: endpoint, reconnect: reconnect, servesTrust: daemon.supports(DaemonCapability.agentSessionTrust.rawValue),
                                           servesKeyedReason: daemon.supports(DaemonCapability.agentSessionStartKeyedReason.rawValue))
            host.linksHost = AgentTabStore.registryHost(of: daemon); host.chatNoted = AgentTabRemoteHost.notesChats(of: machineID) // names from this daemon only (cmux#55668)
            host.servesSide = daemon.supports(DaemonCapability.agentSessionSide.rawValue)
            host.servesFork = daemon.supports(DaemonCapability.agentSessionFork.rawValue); host.knownCapabilities = daemon.connection != nil && daemon.identity != nil
            host.servesMachineLogin = daemon.supports(DaemonCapability.agentSessionLoginMachine.rawValue)
            host.cloudMachineID = services.machines.session(daemon.machineID)?.machineID; host.hostCall = host.cloudMachineID == nil ? nil : services.machines.daemon(machine: key.machine)?.cloudChatCalls(tab: key.key); host.savedChat = host.cloudMachineID.map { CloudSavedChat.reader(machine: $0, auth: services.cloud.auth) } // the tab's store; CloudCallerPolicy decides (cmux#66086); its rows from cmux Cloud's copy while the machine cannot answer (cmux#66354)
            // A composer Cloud send's new chat marks its page's steps on the send's timeline (CloudSendTimelines, cmux#45953).
            if host.cloudMachineID != nil {
                let timelines = services.cloud.sendTimelines, timedMachine = daemon.machineID, timedTab = key.key
                host.cloudSendMark = { step, phases in timelines.mark(step, machine: timedMachine, tab: timedTab, phases: phases) }
            }
            host.servesLogin = daemon.supports(DaemonCapability.agentSessionLogin.rawValue)
            (host.cloudAccount, host.personName) = host.cloudMachineID == nil ? (nil, nil) : (services.cloud.account, services.cloud.auth.user?.displayName)
            // A chat on one of the account's Cloud machines names each turn's hand-off (not behind Labs)
            // once the machine list loaded for the account signed in now (never a previous team's).
            host.cloudHandoffs = host.cloudMachineID != nil && CloudHandoffTurnOpener.refusal(services) == nil
            if host.cloudMachineID != nil, services.cloudTurnRewindHost.offered {
                host.cloudTurnRewind = { [weak services] session in await services?.cloudTurnRewindHost.rows(chat: key.key, session: session) ?? [] }
            }
            // Sources > Add Folder (`cloud.addFolderLive`, on by default; the click checks it again).
            host.cloudFolderAdd = host.cloudMachineID != nil && CloudUploads.addFolderIsOn(services)
            // A Cloud chat shown again (a restored tab) gets its access cards too.
            if host.cloudFolderAdd { services.cloud.accessAsks.start(services: services) }
            // A Cloud machine (the app's own record, never the guest's) starts a chat or asks folder
            // trust only on the Cloud API's owner answer on the link the call goes over, checked as
            // it is sent, through any daemon (the app link's own answer).
            let links = services.machines.session(daemon.machineID).map { CloudMachineLinks(appLink: $0.appLink) }
            host.ownerLink = links?.ownerLink
            if links != nil {
                host.claudeSignedIn = { [weak services] in await services?.chatSignIn.closeChatApproval(key.key, onMachine: machineID) }
            }
            if host.cloudMachineID != nil, let ownerLink = links?.ownerLink {
                host.restoreCloudCredential = { [weak tabs, weak daemon] surface, session, allowReconnect in
                    if !allowReconnect, await daemon?.connection == nil { return false }
                    return await tabs?.restoreModelConnection(tab: key.key, machine: key.machine, surface: surface, sessionID: session, ownerLink: ownerLink, reconnect: allowReconnect ? reconnect : nil, endpoint: endpoint) ?? false
                }
            }
            // A start its older daemon refused updates the machine and tries once more on the link it brought back (the owner's machine only).
            if let cloudMachineID = host.cloudMachineID, let ownerLink = links?.ownerLink, let session = services.machines.session(daemon.machineID) {
                host.updateMachine = { [weak services, weak session] in
                    guard await ownerLink() != nil, let services, let session else { return false }
                    let handshake: @MainActor @Sendable () -> String? = { [weak services] in services.flatMap { CloudMachineUpdates.handshake(session, machines: $0.machines) } }
                    return await CloudWait.updatedThenRelinked(handshake: handshake) { await CloudMachineUpdates.updateNow(cloudMachineID, services: services) }
                }
            }
            host.ownerCloud = RemoteAcpmuxWire.ownerCloud(links?.ownerLink, served: daemon.supports(RemoteAcpmuxWire.ownerCloudCapability))
            if started {
                // The tab may still be provisional here: each handshake reads its store surface.
                host.existing = { [weak tabs] in
                    guard let tabs else { throw CancellationError() }
                    return try await tabs.existingRemoteChat(key.key, machine: key.machine)
                }
            }
            if session == nil {
                // Only a new chat this app opened on that machine starts there, and only through a
                // daemon that serves the verb; never a fallback to this Mac (cx-k21v). It starts at
                // the page's first send, never when the tab opens.
                guard started else { return nil }
                guard daemon.supports(DaemonCapability.agentSessionStart.rawValue) else { return AgentTabRefusedHost(refusal: .startUnsupported(machine: machine)) }
                host.start = { [weak tabs] cwd, harness, model, personKey in
                    guard let tabs else { throw CancellationError() }
                    return try await tabs.startRemoteChat(key.key, machine: machineID, machineName: machine, cwd: cwd, harness: harness, model: model, personKey: personKey,
                                                          ownerLink: links?.ownerLink, teammate: links?.teammate, reconnect: reconnect, endpoint: endpoint)
                }
            }
            // cx-0q7o: the app's own ssh exec to that machine restarts its acpmux with a key.
            if let link = services.machines.sshSession(daemon.machineID) ?? services.machines.server(daemon.machineID)?.link {
                host.approvals = AgentPaneRemoteApprovals(machineID: link.machineID, label: link.host.label, restart: { [weak services, weak link] in
                    guard let services, let link else { return .failed("") }
                    return await services.ssh.restartWithApprovals(link)
                }, prepare: { [weak services, weak link] preparation in
                    guard let services, let link else { return false }
                    return await services.ssh.restartWithApprovalsIfIdle(link, preparation)
                })
            } else if let cloud = services.machines.session(daemon.machineID) {
                // cx-kvmz: a Cloud machine on the Cloud app server link, through the API Worker with the person's session.
                host.approvals = AgentPaneRemoteApprovals(machineID: cloud.machineID, label: cloud.machine.title, restart: { [weak services, weak cloud] in guard let services, let cloud else { return .failed("") }; return await services.cloud.restartWithApprovals(cloud) }, prepare: { [weak services, weak cloud] preparation in guard let services, let cloud else { return false }; return await services.cloud.restartWithApprovalsIfIdle(cloud, preparation) })
            }
            return host
        }
        tabs.listTabsScoped = { [weak services] in
            guard let services else { return [] }
            return services.machines.allWorkspaces.flatMap { workspace, _ in
                workspace.screens.flatMap(\.panes).flatMap(\.tabs).compactMap { tab in tab.agentSession.map { (key: tab.id, record: $0, machine: services.machines.daemon(forTab: tab).machineID) } }
            }
        }
        tabs.listTabs = { [weak tabs] in tabs?.listTabsScoped().map { (key: $0.key, record: $0.record) } ?? [] }
        tabs.tabsNamedScoped = { [weak services] id in
            services?.machines.daemons.filter { $0.store.tab(id: id).map { $0.id == id && $0.agentSession != nil } == true }.map { AgentTabKey(machine: $0.machineID, key: id) } ?? []
        }
        tabs.create = { pane, daemon, record, key, transaction, split in
            guard let connection = daemon.connection else { throw DaemonError.notConnected }
            // Resolve stand-in panes to their daemon pane (rule b, as terminal and browser creates do),
            // so rapid Cmd-D / Cmd-Shift-D / Cmd-T / Cmd-N sequences never fail with "This pane is still opening".
            let target = try await daemon.store.daemonTarget(pane)
            var request = NewConversationTabRequest(agentSession: record, pane: target, origin: createOrigin, mutationID: key,
                                                    transaction: transaction)
            request.split = split
            let response = try await DaemonConnection.retryingLateReplies(NewConversationTabRequest.command, until: DaemonCommandScope.current.map { _ in ContinuousClock.now + AgentSessionWorkspace.firstTabBudget }) { try await connection.request(request) } // keyed: a late reply is asked again; a scripted open waits out a busy daemon, a person's tab (no scope) the 10 s budget
            let created = AgentTabCreated(key: response.tabKey, surface: response.surface)
            // Every event the daemon sent before the reply: the provisional tab settles there.
            return (created, await connection.eventSequence())
        }
        tabs.daemonForTabScoped = { [weak services] key in
            guard let services, let (tab, _) = services.locateTab(key.key, onMachine: key.machine) else { return nil }
            return services.machines.daemon(forTab: tab)
        }
        tabs.daemonListing = { [weak services] tab in services?.machines.daemon(forTab: tab) }
        tabs.moveSelection = { [weak services] provisional, surface in
            if let services { // a New Tab key hold from that tab follows it
                services.keyRouter.newTabInputCoordinator.tabMade(provisional, in: services.agentTabs)
            }
            for controller in services?.windows.controllers ?? [] {
                guard let panes = controller.content?.panes.values else { continue }
                for pane in panes where pane.stripModel.selectedID?.rawValue == provisional {
                    pane.selectWhenReported(surface: surface)
                }
            }
        }
        tabs.bindScoped = { [weak services] key, surface, expected, session, harness in
            guard let services, let (tab, _) = services.locateTab(key.key, onMachine: key.machine), let connection = services.machines.daemon(forTab: tab).connection else { return (.failed, nil) }
            let request = BindConversationTabSessionRequest(surface: surface, session: session, expectedSession: expected, harness: harness)
            let outcome: AgentSessionBindOutcome, sequence: UInt64? // one return: swiftlang/swift#92698 (cx-21wc5)
            do {
                _ = try await connection.request(request)
                (outcome, sequence) = (.taken, await connection.eventSequence())
            } catch {
                let text = String(describing: error)
                services.daemon.logger.error("bind-conversation-tab-session: \(text, privacy: .public)")
                (outcome, sequence) = (text.contains(BindConversationTabSessionRequest.conflictPrefix) ? .conflict : .failed, nil)
            }
            return (outcome, sequence)
        }
        tabs.lookup = { [weak tabs] key in tabs.flatMap { $0.lookupScoped($0.tabKey(key)) } }
        tabs.locate = { [weak tabs] key in tabs.flatMap { $0.locateScoped($0.tabKey(key)) } }
        tabs.rightColumn = { [weak tabs] key in
            guard let tabs else { return .init() }
            return tabs.rightColumnScoped(tabs.tabKey(key))
        }
        tabs.serially = { [weak tabs] chat, turn in
            guard let tabs else { turn({}); return true }
            return tabs.seriallyScoped(tabs.tabKey(chat), turn)
        }
        tabs.locatePane = { [weak tabs] chat, key in tabs.flatMap { $0.locatePaneScoped($0.tabKey(chat), key) } }
        tabs.placeFork = { [weak tabs] key, chat, left in
            guard let tabs else { return }
            tabs.placeForkScoped(tabs.tabKey(key), tabs.tabKey(chat), left)
        }
        tabs.selectInPane = { [weak tabs] key in
            guard let tabs else { return }
            tabs.selectInPaneScoped(tabs.tabKey(key))
        }
        tabs.openInMainPane = { [weak tabs] chat, focus, open, created, finished in
            guard let tabs else { return nil }
            return tabs.openInMainPaneScoped(tabs.tabKey(chat), focus, open, created, finished)
        }
        tabs.showSplit = { [weak tabs] chat, key, focus in
            guard let tabs else { return { _ in } }
            return tabs.showSplitScoped(tabs.tabKey(chat), key, focus)
        }
        tabs.daemonForTab = { [weak tabs] key in tabs.flatMap { $0.daemonForTabScoped($0.tabKey(key)) } }
        tabs.bind = { [weak tabs] key, surface, expected, session, harness in
            guard let tabs else { return (.failed, nil) }
            return await tabs.bindScoped(tabs.tabKey(key), surface, expected, session, harness)
        }
        // Legacy page callbacks still carry a bare id. Resolve that id through the store's
        // unambiguous machine-qualified key, then use the scoped wiring above. New code should
        // pass AgentTabKey directly so duplicate ids remain isolated.
        tabs.openRight = { [weak tabs] chat, session, host in
            guard let tabs else { return false }
            return tabs.openRightScoped?(tabs.tabKey(chat), session, host, nil) ?? false
        }
        tabs.openTool = { [weak tabs] chat, kind, cwd in
            guard let tabs else { return false }
            return tabs.openToolScoped?(tabs.tabKey(chat), kind, cwd) ?? false
        }
        tabs.openMachineBrowser = { [weak services] chat, machine, address in
            guard let services else { return }
            let url = address.isEmpty ? nil : URL(string: address).flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
            CloudFrontedChats.openProxyBrowser(machine, beside: chat, url: url, services: services)
        }
        tabs.runAttach = { [weak tabs] key, request in
            guard let tabs, let runAttachScoped = tabs.runAttachScoped else { throw AgentPaneHostError.timedOut }
            try await runAttachScoped(tabs.tabKey(key), request)
        }
        tabs.gitLink = { [weak tabs] key in tabs.flatMap { $0.gitLinkScoped?($0.tabKey(key)) } }
        tabs.remoteFolder = { [weak tabs] key in tabs.flatMap { $0.remoteFolderScoped?($0.tabKey(key)) } }
        // task-owner: one read of this Mac's name, shown to Macs that see its tabs and on every
        // pane's location row (a pane's handshake awaits it)
        // A showcase run and a run under capture name the showcase Mac (AppEnvironment.namesShowcaseMac).
        let showcase = services.environment.namesShowcaseMac
        AgentPaneModel.localMachineName = Task { [weak tabs] in
            let name = await AgentTabStore.localMachineName(showcase: showcase) { await MacName().displayName() }
            tabs?.localHostName = name
            return AgentPaneModel.rememberLocalMachineName(AgentMachineDisplayName.clean(name) ?? name)
        }
        tabs.onPageBuilt = { [weak services, weak tabs] key in
            services?.cache.hibernation?.agentPages?.pages.pageBuilt(key)
            services?.paneOwedWork.hand(to: tabs?.views.values.map { $0 } ?? []) // a pane made now takes what its chat owes
            // A chat whose agent used an app before its page was made gets its card now.
            services?.computerUsePreviews.replayChats()
        }
        tabs.onCollectingPages = { [weak services] held in services?.cache.hibernation?.agentPages?.pages.holdAwake(held) }
        tabs.idlePanes = ({ [weak services] key, leaving in
            guard let services else { return true }
            let drawnByAnother = services.cache.isRendering(key) && (leaving == nil || services.cache.presenter(of: key) !== leaving)
            return drawnByAnother || services.windows.controllers.contains { $0.showsSelected(key, besides: leaving) }
        }, { [weak services] in services?.cache.presenter(of: $0)?.surfaceWasDisplaced($0) })
        services.madeAgentTabs = tabs
        return tabs
    }

    /// The agent avatars on `model`'s page, for every agent view (tabs, spares and standalone chats):
    /// its cards ask for them, its chat menu sets and removes them over `view`'s window.
    func wireAgentAvatars(_ model: AgentPaneModel, view: AgentPaneView) {
        model.onAgentAvatar = { [weak self] session in await self?.agentAvatars?.avatar(session) }
        model.onSetAgentAvatar = { [weak self, weak view] session in
            guard let self, let agentAvatars else { return nil }
            let src = await agentAvatars.choose(session, window: view?.window)
            if src != nil { agentAvatarChanged(session) }
            return src
        }
        model.onRemoveAgentAvatar = { [weak self] session in
            self?.agentAvatars?.remove(session)
            self?.agentAvatarChanged(session)
        }
        model.onChiefFace = { [weak self] chief in await self?.chiefFace?(chief) ?? [:] }
        model.onMiniSubject = { [weak self] in self?.mini?.subject.chat?.session }
        model.onShowInMini = { [weak self, weak model] session in if let model, let registry = self?.actionRegistry { self?.mini?.show(session: session, of: model, registry: registry) } }
    }

    /// Every agent page (tabs and standalone chats) asks for session `session`'s avatar again: a
    /// Set or Remove in one pane reaches the cards and chips that other panes draw of the same session.
    func agentAvatarChanged(_ session: String) {
        for view in views.values { view.agentAvatarChanged(session) }
        for view in standaloneViews.allObjects { view.agentAvatarChanged(session) }
    }
}

extension AgentTabStore {
    /// Keep the Cloud chat actions aligned with the current Cloud account. This runs at
    /// construction and on each observed sign-in/account transition, so sign-in restores them.
    /// A Cloud machine reaches models through its edge, so no action here moves a login to it.
    func syncCloudAccountActions(services: AppServices) {
        if services.cloud.auth.isSignedIn {
            tryAnotherApproach = { [weak services] (chat: String, session: String, throughSeq: Int) async throws -> [String: Any] in
                guard let services else { throw CancellationError() }
                return try await cloudTryAnotherApproach(chat: chat, session: session, throughSeq: throughSeq, services: services)
            }
        } else {
            tryAnotherApproach = nil
        }
        cloudTurnRewind = services.cloudTurnRewindHost
        cloudFolderAdd = { [weak services] chat, session in
            guard let services else { throw CancellationError() }
            return try await CloudUploads.addFolder(tab: chat, session: session, services: services)
        }
    }
}
