import Foundation

/// The page's `ready` and `reconnect`: the host's handshake for this pane's session, filled in
/// with its seed, new tab page, start folder and link scheme. Its connection stays on the model
/// until the page's `transport.open`; the reply never encodes it.
@MainActor
enum AgentPaneHandshakeReply {
    static func reply(to request: AgentPaneRequest, in model: AgentPaneModel) async -> [String: Any] {
        // A page that loaded again starts without the tab row: it is offered again.
        // Its native tools were the old page's: they go too, so no stale button sends an old id to the new page.
        if request == .ready {
            model.tabRow.pageLoaded()
            model.sessionInfo.pageLoaded()
            model.setToastAvoidance(nil)
            model.hostGlass.pageLoaded()
            model.setTabRowTools([])
        }
        model.setCheckpointAvailable(false)
        model.pageCommands = []
        // The store's start folder is read while acpmux connects, not after (Leo, 2026-11-03: "why does
        // it even take time to read settings?"): ``AgentPaneStartFolders/apply(to:ready:model:)`` takes it.
        model.startFolders.prefetch(for: model)
        // So is the last quit's state (AgentPaneRelaunchWake): its read runs beside acpmux's handshake, and a
        // retried `ready` awaits the same read (goal restart-to-chat: the ready reply was ~320 ms of serial awaits).
        if request == .ready, model.pendingWake == nil, let source = model.wakeSource {
            let read = Task { await source() }
            model.wakeSource = { await read.value }
        }
        // Each step's end, for the relaunch bench (first ready only: the App keeps each name's first time).
        let step: (String) -> Void = { name in if request == .ready { AgentPaneLaunchTimings.shared.mark("agent_pane.ready.\(name)") } }
        do {
            var handshake = request == .ready
                ? try await model.host.handshake(sessionId: model.sessionId)
                : try await model.host.reconnectHandshake(sessionId: model.sessionId)
            step("host")
            // Each await of the page's handshake, for the relaunch bench (bench_relaunch_reconnect.py PHASES).
            AgentPaneLaunchTimings.shared.mark("agent_pane.handshake_endpoint")
            await takeSeed(into: &handshake, in: model)
            // The surface holds after the chat has a session (a reload
            // of the quick panel stays compact).
            handshake.surface = model.seed?.surface
            // A chat opened for its workspace gets its context until it has a session (cx-ihyx2).
            // A chat on another machine does not: its remote wire carries only the prompt text.
            if model.sessionId == nil, model.seed?.workspaceContext == true, handshake.connection?.remote == nil {
                handshake.workspaceContext = true
            }
            // A new tab page is a new chat on every host, the mock included: the page
            // never falls back to the most recent session behind it. Its chat starts in
            // the page's folder unless a seed named one.
            if model.sessionId == nil, handshake.peer == nil, let newTab = model.newTabForPage {
                handshake.newTab = newTab
                handshake.newSession = true
                if handshake.cwd == nil { handshake.cwd = model.tabsNewTabFolder }
            }
            if model.sessionId == nil, let folderNeeded = model.seed?.folderNeeded { handshake.folderNeeded = AgentPaneHandshake.FolderNeeded(reason: folderNeeded.reason) }
            handshake.linkScheme = model.linkScheme
            handshake.tab = model.tabKey()
            // A chat on another machine names that machine (its host set it), never this Mac.
            let localName = await AgentPaneModel.localMachineName?.value
            AgentPaneLaunchTimings.shared.mark("agent_pane.handshake_machine")
            if handshake.machineName == nil { handshake.machineName = localName }
            // The picker's local row starts a chat on the page's own acpmux: this Mac's, never replaced by a
            // seeded chat's peer or Cloud machine, or the machine a remote route attaches the page to.
            handshake.localMachineName = handshake.connection?.remote?.machine ?? localName
            // A pane attaches only to the exact session its tab recorded: a session the
            // daemon lacks (gone, or a recreated daemon's) shows "This chat isn't
            // available", never another chat (P1 2026-10-09).
            if model.sessionId != nil { handshake.sessionMustExist = true }
            // A chat its host already started (on another machine) gets no new-chat folder steps:
            // they read this Mac's folders and disk (cx-k21v).
            let started = handshake.connection?.remote != nil
            if started { await model.startFolders.applyRemote(to: &handshake, model: model) }
            // A peer's folder belongs to that peer. Never resolve it against this Mac's
            // workspace/agent-home or read local Git data at the same path.
            let filled = started || handshake.peer != nil ? false : await model.startFolders.apply(to: &handshake, ready: request == .ready, model: model)
            step("folders")
            AgentPaneLaunchTimings.shared.mark("agent_pane.handshake_folders")
            if !started, handshake.peer == nil {
                handshake.githubRepository = await AgentPaneGitHubRepository.read(at: handshake.cwd)
                // Its pull requests' diffs are read from this folder before GitHub (GitHubLocalDiff).
                if let repository = handshake.githubRepository, let cwd = handshake.cwd {
                    AgentReplyPullRequests.shared.noteFolder(cwd, of: repository)
                }
                step("repository")
            }
            AgentPaneLaunchTimings.shared.mark("agent_pane.handshake_github")
            // Only a fresh page reads it; a reconnect keeps it for the page's own ready.
            if request == .ready {
                // Where this tab left the chat rides on the reply, as on an adopt event
                // (AgentPaneView+SessionAdopt): the page asked for it before it connected to acpmux.
                // The tab's key as it is now, which is what the page's own ask would be answered by.
                handshake.place = AgentPaneHandshake.Place(session: handshake.sessionId, tab: model.tabKey(), in: AgentPaneScrollAnchors.shared)
                // At launch the last quit's state may still be read (AgentPaneRelaunchWake.hand): wait for it here.
                if model.pendingWake == nil, let source = model.wakeSource { model.pendingWake = await source() }
                AgentPaneLaunchTimings.shared.mark("agent_pane.handshake_wake")
                model.wakeSource = nil
                step("wake")
                handshake.wake = model.pendingWake
                (model.handedWake, model.pendingWake) = (model.pendingWake, nil)
                model.openWaits.ran(.handshake)
            }
            // Read pending reveals after the last `await` so a `revealTurn` arriving while
            // `ready` was suspended (e.g. awaiting `wakeSource`) rides on this handshake
            // instead of staying stranded in `pendingRevealTurn` once `hasHandshake` flips true.
            // A subagent's pane stays its subagent's: a fresh page opens on the one the last page showed.
            let chat = model.sessionId ?? handshake.sessionId
            if let opened = AgentPaneShownSubagent(reveal: model.pendingRevealTurn, session: chat) { model.shownSubagent = opened }
            if request == .ready { handshake.subagentPane = model.shownSubagent?.subagent(of: chat) }
            handshake.revealTurn = model.pendingRevealTurn
            model.pendingRevealTurn = nil
            if let chat,
               let toneSubagent = AgentPaneShownSubagent(reveal: handshake.revealTurn, session: chat)?.subagent ?? handshake.subagentPane {
                handshake.subagentTone = SubagentTabTitles.shared.tone(of: toneSubagent, of: chat)
            }
            // The page opens on the wake's subagent (when no reveal opens another): the next page built does too.
            if request == .ready,
               AgentPaneShownSubagent(reveal: handshake.revealTurn, session: chat) == nil,
               let woken = AgentPaneShownSubagent(subagent: handshake.wake?.subagentPane, session: chat) {
                model.shownSubagent = woken
                if handshake.subagentTone == nil {
                    handshake.subagentTone = SubagentTabTitles.shared.tone(of: woken.subagent, of: woken.session)
                }
            }
            model.hasHandshake = true
            // A handshake starts a connection: the page says when its client is ready (`pane.clientReady`).
            model.clientReady = false
            model.acpmuxRestartOffered = nil
            // A filled-in folder stays the workspace's, no root of its own (cx-9aps).
            if let cwd = handshake.cwd, !filled { model.handshakeCwd = cwd }
            if let session = handshake.sessionId { model.transport.sessions.add(session) }
            if handshake.connection?.remote != nil || handshake.peer != nil { model.remoteChat = true }
            // The connection stays here; the reply never encodes it.
            model.pendingConnection = handshake.connection
            model.transport.acpmuxSocket = handshake.connection?.remote == nil ? handshake.connection?.socketPath : nil
            model.transport.acpmuxExecutable = handshake.connection?.remote == nil ? handshake.connection?.executable : nil
            handshake.connection = nil
            // A reconnect's page keeps its screen and reads no New Tab context (webviews App.tsx), so its reply
            // carries none: a send here would mark its document with a shared text that the page did not keep.
            if request == .reconnect { handshake.newTab = nil }
            return AgentPaneReply.handshake(handshake, newTab: handshake.newTab.flatMap { model.newTabReply($0) })
        } catch {
            let message = AgentPaneHostError.userMessage(for: error)
            var reply = AgentPaneReply.failure(code: "host_unavailable", message: message)
            // The page shows nothing while a daemon starts or restarts and its retries can outlast it, no chip for a
            // restart the host carries out, a refused machine's name, and Restart acpmux when another binary holds
            // this app's socket (cmux-agent-pane-policy `handshake_reply`).
            let (details, restart) = AgentPaneHostError.failureDetails(for: error)
            if restart, case .daemonRefused(_, _, _, _, let owner?) = error as? AgentPaneHostError {
                model.acpmuxRestartOffered = owner
            } else {
                model.acpmuxRestartOffered = nil
            }
            if let details, var failure = reply["error"] as? [String: Any] {
                failure["details"] = details
                reply["error"] = failure
            }
            return reply
        }
    }

    /// The seed's part of a handshake: only a chat without a session yet starts from its seed. The seed hands its
    /// draft and prompt out once (``AgentPaneSeedSource/take()``), here.
    static func takeSeed(into handshake: inout AgentPaneHandshake, in model: AgentPaneModel) async {
        // Only a chat without a session yet starts from the seed.
        guard model.sessionId == nil, let seed = await model.seed?.take() else { return }
        if let hold = model.seed?.firstPromptHold { model.seed?.firstPromptHold = nil; model.transport.firstPromptHold = hold }
        handshake.cwd = seed.cwd
        handshake.draft = seed.draft
        handshake.prompt = seed.prompt
        handshake.promptAttachments = seed.promptAttachments
        // A prompt a person's own action seeded goes out by itself with a single-use
        // ticket bound to its promptId (cx-k21v gap 4, chief: person only). The seed hands
        // its prompt out once, so a reload gets neither the prompt nor a ticket again.
        if (seed.prompt?.isEmpty == false || seed.promptAttachments?.isEmpty == false), seed.promptBy.sendsBySelf {
            let issued = model.transport.gestures.issueSeedTicket()
            handshake.promptTicket = AgentPaneHandshake.PromptTicket(promptId: issued.promptId, ticket: issued.ticket)
        } else if seed.prompt?.isEmpty == false || seed.promptAttachments?.isEmpty == false {
            // A CLI, MCP or script seed waits in the composer for the person's own Send.
            model.transport.gestures.holdAutomationSeed()
        }
        handshake.harness = seed.harness
        handshake.model = seed.model
        handshake.effort = seed.effort
        handshake.peer = seed.host
        if let peer = seed.host { handshake.machineName = peer }
        if seed.showsHarnesses { handshake.harnesses = true }
        if seed.picksCloud { handshake.pickCloud = true }
        handshake.cloudStartHandoff = seed.cloudStartHandoff
        handshake.autoCloudStartKey = seed.autoCloudStartKey
        (handshake.adopt, handshake.pastTurns) = (seed.adopt, await AgentPanePastTurn.turns(of: seed.pastChat))
        model.transport.endsTerminal = seed.adopt.flatMap { $0.endsTerminal == nil ? nil : $0 } // the host's, for the relay: the page never has it
    }

    /// What a new chat's seed hands a page that answered its handshake before the chat's tab existed (a prewarmed
    /// spare the tab adopted, ``AgentPaneSeedAdopter``): the seed, the chat's start folder and its GitHub repository,
    /// each as that chat's own `ready` reply carries it. The page takes it from its `acpmux-seed-adopt` event
    /// (webviews newtab/seedAdoption.ts) as it takes those fields from a handshake.
    static func seedAdoption(in model: AgentPaneModel) async -> AgentPaneHandshake {
        var handshake = AgentPaneHandshake(transport: .acpmuxBridge, newSession: true)
        await takeSeed(into: &handshake, in: model)
        let filled = await model.startFolders.apply(to: &handshake, ready: true, model: model)
        handshake.githubRepository = await AgentPaneGitHubRepository.read(at: handshake.cwd)
        if let repository = handshake.githubRepository, let cwd = handshake.cwd {
            AgentReplyPullRequests.shared.noteFolder(cwd, of: repository)
        }
        // A filled-in folder stays the workspace's, no root of its own (cx-9aps).
        if let cwd = handshake.cwd, !filled { model.handshakeCwd = cwd }
        handshake.tab = model.tabKey()
        return handshake
    }

    /// `acpmux.restart`: the person's Restart acpmux on a refusal that named another binary on this
    /// app's socket. Page script cannot make a gesture, and only a refusal that offered it counts:
    /// the page cannot stop a daemon the app uses. Answers `{stopped}`; the page then asks for a
    /// handshake again, which starts this app's daemon.
    static func restartAcpmux(in model: AgentPaneModel) async -> [String: Any] {
        guard model.transport.gestures.consume() else {
            return AgentPaneReply.failure(code: "acpmux.gesture_required", message: AgentPaneModel.shellGestureMessage)
        }
        guard let owner = model.acpmuxRestartOffered else { return AgentPaneModel.unsupported("acpmux.restart") }
        model.acpmuxRestartOffered = nil
        return AgentPaneReply.success(["stopped": await model.host.restartAcpmux(owner: owner)])
    }
}
