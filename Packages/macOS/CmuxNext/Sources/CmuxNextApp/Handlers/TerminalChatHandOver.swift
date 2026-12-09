import CmuxAgentBrands
import CmuxNextActions
import CmuxNextAgentLanes
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextHistory
import CmuxNextTabs
import CmuxNextTerminal
import CmuxNextWakeups
import CmuxNextWindowRules
import Foundation

/// Switch to Terminal's hand-off of a chat's conversation to a terminal (``TerminalChatHandler``): the terminal it
/// opens or types into, the chat tab that terminal replaces, and what the app reads of that terminal.
extension TerminalChatHandler {
    /// The hand-off of chat `tab`'s session to a terminal, ready to run: `open` opens a new terminal right after the
    /// chat's tab (the tasks of its creation; none when the workspace has no pane for it). `typed`, when the terminal
    /// this session's last hand-off opened is still there (its agent quit by itself, or another view took the
    /// conversation back), types the resume line into that terminal if it is back at its own shell, else opens a new
    /// one: never one more terminal each time.
    /// `waits`: the release waits for the chat (a turn, background work), so the chat's tab stays until the terminal
    /// holds the conversation. An idle chat's tab goes at once: the terminal takes its slot from its first frame.
    static func handOver(harness: String, session: String, chat: (pane: PaneController, id: StripTabID), tab: TabModel,
                                 stopsWork: Bool, waits: Bool, invocation: ActionInvocation, services: AppServices) throws
        -> (open: @MainActor () -> [ActionWork], typed: (@MainActor () async -> ActionWorkFailure?)?) {
        let tabs = services.agentTabs, key = "\(harness):\(session)"
        guard let acpmux = QuitAgents.environment(services), let run = tabs.session(of: tab.id) else {
            throw ActionFailure(message: MiscHandlerStrings.terminalChatStopFailed)
        }
        let cwd = tabs.existingView(tab.id)?.model.transport.sessions.folder(of: run) ?? tab.cwd
        let target = chat.pane, line = TerminalChatTabs.resumeHere(acpmux, run: run, stopsWork: stopsWork) + "\r"
        // The terminal that takes an idle chat's cell reads as that chat does, with the terminal agent's mark, while its
        // agent runs the conversation (`TerminalChatTabs.faces`). Beside a chat that stays for now, it reads as itself.
        let face = waits ? nil : target.stripModel.tab(chat.id).map { TerminalChatTabs.terminalFace($0, harness: harness, machine: target.daemon.machineID, run: run) }
        let open = { @MainActor () -> [ActionWork] in
            // Until the terminal's hooks report the session, a second Toggle shows it instead of resuming again.
            tabs.terminalHandOffs[key] = WindowRules.HandOff(deadline: Date().timeIntervalSince1970 + handOffSeconds)
            let work = services.registry.capturingWork {
                // In the chat's slot, in its pane (Home's dock too: the terminal takes the place of a tab that is there,
                // it is no new tab of the dock), and selected there. Beside a chat that stays for now, right after it.
                let store = target.daemon.store, machine = target.daemon.machineID
                let listed = { @MainActor (made: TabModel) in
                    tabs.terminalHandOffs[key]?.tab = made.id; tabs.terminalHandOffs[key]?.machine = machine
                    // The last hand-off's terminal, when its shell is gone, goes: the conversation has one tab.
                    let now = TerminalChatTabs.Holder(tab: made.id, machine: machine)
                    if let old = tabs.terminalChat.holders[key], old != now, let (last, home) = services.locateTab(old.tab, onMachine: old.machine), last.dead {
                        services.paneController(for: home)?.close([StripTabID(last.id)])
                    }
                    tabs.terminalChat.holders[key] = now
                    tabs.terminalLineBefore[made.id] = nil
                    replaces(chat: tab, run: run, with: made.id, onMachine: machine, atOnce: !waits, in: target, services: services)
                }
                let opened = { @MainActor (surface: SurfaceID) in
                    if let made = store.tab(surface: surface) { return listed(made) }
                    // The daemon answered before the store lists the tab: the hand-off's record waits for the list.
                    // task-owner: this hand-off; event-driven (Observation of the tab list), ended by it or by the limit
                    // main-hop-allow: the daemon made the tab in the action's own work; this only waits for the store to
                    // list it. Each wakeup is one store lookup, and the wait ends at `NewTabSlot.listLimit`.
                    Task { @MainActor in
                        let found: @MainActor @Sendable () -> Bool = { _ = store.tabListRevision; return store.tab(surface: surface) != nil }
                        await ObservationDeadline(owner: "terminal-chat.listed").until(found, limit: NewTabSlot.listLimit)
                        if let made = store.tab(surface: surface) { listed(made) }
                    }
                }
                // Its look, as soon as the daemon made the tab and before its cell first draws: the line is typed after that (a
                // round trip), and the cell read as a new shell's (its folder) for those frames.
                target.newTerminalTab(cwd: cwd, typing: line, whenMade: { tabs.terminalChat.keep(face, on: $0) }, then: waits ? NewTabSlot.placing(after: tab, services: services, then: opened)
                    : NewTabSlot.placing(replacing: tab.id, onMachine: target.daemon.machineID, services: services, then: opened))
            }
            if work.isEmpty { tabs.terminalHandOffs[key] = nil }
            return work
        }
        // The terminal its last hand-off opened, on the machine that has it (a forked workspace keeps its tab ids).
        guard let holder = tabs.terminalChat.holders[key], let its = liveTerminal(holder.tab, onMachine: holder.machine, services: services) else { return (open, nil) }
        let held = holder.tab
        // Set before the read: a second Toggle during it shows this terminal and types nothing.
        tabs.terminalHandOffs[key] = WindowRules.HandOff(deadline: Date().timeIntervalSince1970 + handOffSeconds, tab: held, machine: its.machine)
        return (open, {
            let info = await its.connection.readProcessInfo(its.surface, timeout: .seconds(1)) // timeout: a local process read; with no answer nothing is typed into the terminal
            if TerminalProcessInfoRequest.atShell(info), let shell = info?.foregroundExecutable {
                // Ctrl-U first: nothing half typed at the prompt joins the line. The daemon writes only while the
                // shell it read is still the foreground program.
                tabs.terminalLineBefore[held] = services.cache.existingTerminal(held)?.session.model.lastCommand
                if (try? await its.connection.send(its.surface, bytes: Data(("\u{15}" + line).utf8), expectForeground: shell)) != nil {
                    if invocation.allowsViewChange { _ = services.revealTab(held, onMachine: its.machine) }
                    replaces(chat: tab, run: run, with: held, onMachine: its.machine, atOnce: !waits, in: target, services: services)
                    return nil
                }
            }
            return await opened(open(), key: key, run: run, services: services)
        })
    }

    /// The conversation has one tab (user 2026-12-03: "replace the chat tab with the terminal tab and vice versa"): chat
    /// `chat`'s tab closes for terminal `terminal`, which runs the resume of its run. The run itself stays in acpmux, so
    /// Switch to Chat on the terminal brings this chat back (``takeOver(_:existing:terminal:in:invocation:services:)``).
    /// - `atOnce` (an idle chat: its release waits for nothing): the tab closes now, so the terminal takes its slot from
    ///   its first frame. If the resume line ends there without the conversation (it was refused:
    ///   ``lineEnded(_:services:)``) or the terminal closes first, the chat's tab comes back beside it at once. A shell
    ///   that tells nothing of its commands gets ``replaceSettles`` instead.
    /// - Otherwise (a chat mid-turn, or with background work): the tab closes once the terminal holds the conversation
    ///   (its run's lane `watches`), not before, so the chat shows its turn until then.
    static func replaces(chat: TabModel, run: String, with terminal: String, onMachine machine: String, atOnce: Bool,
                                 in pane: PaneController, services: AppServices) {
        let lanes = services.agentLanes
        let held: @MainActor @Sendable () -> Bool = { lanes.lane(run)?.watches == true } // the release is done: the terminal runs the conversation
        let open: @MainActor @Sendable () -> Bool = { services.locateTab(terminal, onMachine: machine) != nil }
        let closes = { @MainActor in
            guard let (tab, home) = services.locateTab(model: chat) else { return }
            services.paneController(for: home)?.close([StripTabID(tab.id)])
        }
        // The terminal reads as its chat does (`TerminalChatTabs.faces`) while its agent runs there: from the tab's first
        // frame (a new shell until the agent starts), until the agent is over (the tab is a shell's again).
        let faces = services.agentTabs.terminalChat, surface = services.locateTab(terminal, onMachine: machine)?.0.surface
        let runs: @MainActor @Sendable () -> Bool = { services.locateTab(terminal, onMachine: machine).map { !$0.0.dead && $0.0.agent.map { $0.state != .done } == true && !$0.0.displayTitle.isEmpty && !TerminalTitle.isBareShell($0.0.titleText) } ?? false }
        // The resume line ran to its end and the terminal does not hold the conversation: the hand-off did not happen.
        // Read with the tab's title: the terminal's view (the mark's source) can come after this wait starts, and its
        // tab's title changes when the line starts and when the shell's prompt is back, so the mark is read again then.
        let ended: @MainActor @Sendable () -> Bool = { _ = services.locateTab(terminal, onMachine: machine)?.0.titleText; return lineEnded(terminal, services: services) }
        if atOnce { closes() }
        // task-owner: this hand-off; event-driven (Observation of the run's lane and of the terminal's tab), ended by either or by the limit
        // main-hop-allow: the action's effect already ran in its turn (the terminal is made); this only waits for the
        // terminal to hold the conversation, then closes the chat's tab or opens it again, once. Each wakeup is one lane
        // lookup and two tab lookups, and every wait ends at `replaceLimit` or `replaceSettles`.
        Task { @MainActor in
            if !held(), open() { await ObservationDeadline(owner: "terminal-chat.replace").until({ held() || !open() || ended() }, limit: atOnce ? replaceSettles : replaceLimit) }
            if held(), open() {
                if !atOnce {
                    // A terminal that opened beside its chat (a turn ran) read as itself: two tabs. From the frame the chat's
                    // tab goes it reads as that chat: one conversation, one name.
                    if let surface, !faces.keepsFace(surface), let (tab, home) = services.locateTab(model: chat),
                       let shown = services.paneController(for: home)?.stripModel.tab(StripTabID(tab.id)) {
                        faces.keep(TerminalChatTabs.terminalFace(shown, harness: lanes.lane(run)?.harness, machine: machine, run: run), on: surface)
                    }
                    closes()
                }
                if let surface, faces.keepsFace(surface) {
                    await ObservationDeadline(owner: "terminal-chat.named").until({ runs() || !open() || ended() }, limit: replaceSettles)
                    if runs() { await ObservationDeadline(owner: "terminal-chat.runs").until({ !runs() }, limit: replaceLimit) }
                    faces.dropFace(surface, of: run) // not the look a Switch to Chat keeps until the tab closes
                }
                return
            }
            if let surface { faces.dropFace(surface, of: run) }
            // The hand-off did not happen and the chat's tab is gone: it comes back, right after the terminal when that is
            // still there, and goes again if the terminal holds the conversation after all.
            guard atOnce, !held(), services.agentTabs.tab(showing: run) == nil else { return }
            let beside = services.locateTab(terminal, onMachine: machine)
            let controller = beside.flatMap { services.paneController(for: $0.1) } ?? pane
            let placed = beside.flatMap { NewTabSlot.placing(after: $0.0, services: services, then: { (key: String) in
                guard let back = services.locateTab(key, onMachine: machine)?.0 else { return }
                replaces(chat: back, run: run, with: terminal, onMachine: machine, atOnce: false, in: controller, services: services)
            }) }
            _ = services.agentTabs.openTab(in: controller, session: run, select: beside == nil, then: placed)
        }
    }

    /// How long a hand-off's terminal may wait for the chat's turn before the chat's tab is left where it is, and how
    /// long an idle chat's hand-off may take, with no word of its shell, before its tab comes back. A new shell reads
    /// its start files first, and the resume line waits typed until then: 13 s and more on a Mac under load
    /// (2026-12-03, load 64), which a shorter limit read as a hand-off that failed.
    static let replaceLimit: Duration = .seconds(6 * 60 * 60), replaceSettles: Duration = .seconds(60)

    /// Whether the resume line typed into terminal `terminal` ran to its end: its shell finished a command since
    /// (the shell integration's mark, `TerminalSurfaceModel.lastCommand`). The line becomes the agent, so it ends
    /// only when the resume was refused or the agent is over. A shell that still reads its start files has finished
    /// nothing, however long it takes. No mark (a shell without the integration, a terminal with no view) says
    /// nothing: false.
    static func lineEnded(_ terminal: String, services: AppServices) -> Bool {
        TerminalChatRules.lineEnded(last: services.cache.existingTerminal(terminal)?.session.model.lastCommand, before: services.agentTabs.terminalLineBefore[terminal])
    }

    /// Waits for the hand-off's new terminal (`work`, its creation's tasks). One that failed is no hand-off, and a
    /// terminal the daemon made before it failed (it refused the typed line) does not read as chat `run`.
    static func opened(_ work: [ActionWork], key: String, run: String, services: AppServices) async -> ActionWorkFailure? {
        if work.isEmpty { return "\(MiscHandlerStrings.terminalChatNoPane)" }
        for task in work {
            guard let failure = await task.value else { continue }
            services.agentTabs.terminalHandOffs[key] = nil
            services.agentTabs.terminalChat.dropFaces(of: run)
            return failure
        }
        return nil
    }

    /// How long a hand-off lasts before its terminal exists, and how old one is before a terminal whose shell tells
    /// nothing of its commands can be read as done with it (``lineEnded(_:services:)`` says so at once where it can).
    static let handOffSeconds: Double = 60

    /// The live terminal tab `id` of `machine` (never a same-id tab of another: a forked workspace keeps its ids),
    /// with the connection that reads and types into it.
    static func liveTerminal(_ id: String, onMachine machine: String?, services: AppServices) -> (connection: DaemonConnection, surface: SurfaceID, machine: String)? {
        guard let machine, let daemon = services.machines.daemon(machine: machine), let tab = daemon.store.tab(idOrResource: id),
              tab.isLiveTerminal, let connection = daemon.connection else { return nil }
        return (connection, tab.surface, machine)
    }
}
