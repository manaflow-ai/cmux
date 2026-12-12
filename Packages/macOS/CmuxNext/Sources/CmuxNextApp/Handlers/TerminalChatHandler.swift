import CmuxNextActions
import CmuxNextAgentLanes
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextHistory
import CmuxNextTabs
import CmuxNextTerminal
import CmuxNextWakeups
public import CmuxNextWindowRules // the two faces conform to its ports (bottom of the file)
import Foundation

/// Open Terminal as Chat (`palette.openTerminalChatView`; the palette and `cmux agent
/// open-terminal-as-chat`, so MCP's action run too): the Claude Code or Codex session the focused
/// terminal runs (`TabModel.agent`, from the daemon's agent state) opens as an agent chat tab
/// beside the terminal, resuming the same session over ACP (acpmux adopt, as Open Chat and the
/// classic import resume an outside chat). The terminal stays open: closing it would end the
/// running agent. A tab that already resumes the session is shown instead of a second one.
/// Toggle Terminal and Chat (`palette.toggleTerminalChat`) does that from the terminal (View Only:
/// the terminal keeps running it), and from the chat shows the terminal running the session it
/// resumes, else resumes the session in a new terminal in the chat's place: one action flips the two views.
/// A session its chat cannot follow (Antigravity: one process runs a conversation) is handed over instead
/// of shared, and the two cases that would lose work ask first (TerminalChatHandOff.swift).
enum TerminalChatHandler {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        registry.bindEffect("palette.openTerminalChatView", requires: nil, effect: { try open($0, context: context) })
        registry.bindEffect("palette.toggleTerminalChat", requires: nil, effect: { try toggle($0, context: context, watches: true) })
        // Each row reads as the way it goes (user 2026-11-20, the switch back "inside the 3 dots thing"): Switch to
        // Chat on a terminal, Switch to Terminal on a chat, in the pane's ⋮, the tab's right-click and the palette.
        // The CLI and MCP keep the catalog's title and id.
        ActionTargetTitles.set("palette.toggleTerminalChat", in: registry) { invocation in
            targetTab(invocation, context: context).flatMap { switchTitle(of: $0, services: context.services) }
        }
        ActionTargetTitles.setPaletteTitle("palette.toggleTerminalChat", in: registry) {
            targetTab(ActionInvocation(), context: context).flatMap { switchTitle(of: $0, services: context.services) }
        }
    }

    /// The row's title on `tab`, the way Toggle goes from it: a terminal running a Claude Code or Codex session
    /// switches to its chat, a chat with such a session to its terminal; nil (the catalog's "Toggle Terminal and Chat")
    /// for any other tab. Reads only the tab and its session: a palette title must not walk every machine's agents.
    static func switchTitle(of tab: TabModel, services: AppServices) -> String? {
        if tab.kind == .pty {
            // The route's own answer (a terminal's facts walk nothing), so the title never promises a switch it refuses.
            guard case .toChat? = WindowRules().terminalChatToggle(facts(tab, services: services, membership: true).facts) else { return nil }
            return MiscHandlerStrings.terminalChatSwitchToChat
        }
        guard services.agentTabs.isAgentTab(tab.id), let session = chatSession(of: tab, services: services),
              WindowRules().agentHarness(session.harness) != nil else { return nil }
        return MiscHandlerStrings.terminalChatSwitchToTerminal
    }

    /// The tab `invocation` names (a menu row's), else the focused pane's selected tab (the palette's).
    private static func targetTab(_ invocation: ActionInvocation, context: AppActionContext) -> TabModel? {
        if let target = invocation.target, target.kind == .tab {
            // A named machine never falls back to a same-id tab of another (a fork keeps its ids).
            return context.targetTab(target.id, invocation)?.0
        }
        guard let (pane, id) = context.scope(invocation).tab else { return nil }
        return pane.tab(id)
    }

    private static func open(_ invocation: ActionInvocation, context: AppActionContext) throws -> ActionEffect {
        guard let (pane, id) = context.scope(invocation).tab, let tab = pane.tab(id), tab.kind == .pty else {
            throw ActionFailure(message: MiscHandlerStrings.noTerminal)
        }
        return try toggle(invocation, context: context)
    }

    static func toggle(_ invocation: ActionInvocation, context: AppActionContext, watches: Bool = false, asker: TabModel? = nil) throws -> ActionEffect {
        guard let (pane, id) = context.scope(invocation).tab, let tab = pane.tab(id) else {
            throw ActionFailure(message: MiscHandlerStrings.terminalChatNotAgentTab)
        }
        let services = context.services, tabs = services.agentTabs, terminal = tab.kind == .pty
        // On a terminal, `mode: chat` is its own chat asking for the conversation (`takeBack` runs the switch from the
        // terminal that reports it), and Switch to Chat (`watches`) asks for it too (``switchFacts``). Open Terminal as
        // Chat asks nothing: the terminal stays open.
        let asked = terminal && invocation["mode"]?.stringValue == "chat"
        let read = switchFacts(tab, services: services, asksBack: watches || asked), key = read.key, terminals = read.terminals
        // A chat that asks for its conversation back (`mode: chat`) never goes the other way (TerminalChatHandOff).
        if !terminal, invocation["mode"]?.stringValue == "chat" {
            return try takeBack(invocation, chat: tab, holder: terminals.first, context: context, watches: watches)
        }
        // The route is Rust's (cmux-window-rules `tabs::terminal_chat_toggle`).
        switch WindowRules().terminalChatToggle(read.facts) {
        case .notAgentTab?, nil: throw ActionFailure(message: MiscHandlerStrings.terminalChatNotAgentTab)
        case .noSession?: throw ActionFailure(message: terminal ? MiscHandlerStrings.terminalChatNoSession : MiscHandlerStrings.terminalChatNoTerminal)
        case .unsupportedHarness?: throw ActionFailure(message: MiscHandlerStrings.terminalChatHarness)
        case .noTerminal?: throw ActionFailure(message: MiscHandlerStrings.terminalChatNoTerminal, isQuiet: true) // no row offers it
        // No longer answered (a chat mid-turn resumes in a terminal that waits for the turn); kept for decoding.
        case .busy?: throw ActionFailure(message: MiscHandlerStrings.terminalChatBusy)
        case .handingOff(let made)?:
            // An earlier Toggle is resuming the session: its terminal shows, and nothing resumes it twice.
            // A hand-off whose terminal no longer runs it is over, though nothing reports that (its agent quit by itself
            // and the chat took the conversation back, or the resume was refused there): the terminal's daemon is
            // asked, and the route is read again without the hand-off. Never while the chat is held (the terminal's
            // agent runs), and never before the resume line ran to its end there (a new shell reads its start files
            // first, for as long as it takes: a second resume would be refused in a second terminal). A shell that
            // tells nothing of its commands is asked once the hand-off is old.
            if let made, let key, !read.facts.held, let started = tabs.terminalHandOffs[key].map({ $0.deadline - handOffSeconds }),
               lineEnded(made, services: services) || Date().timeIntervalSince1970 - started > handOffSeconds,
               let its = liveTerminal(made, onMachine: tabs.terminalHandOffs[key]?.machine, services: services),
               let acpmux = QuitAgents.environment(services)?.executable {
                // action-wait-allow: the terminal's own daemon says what runs in it (a local read, 1 s at most): no fact of the tab says that a hand-off's agent is gone
                return .waiting(.externalProcess) {
                    guard TerminalProcessInfoRequest.handOffEnded(await its.connection.readProcessInfo(its.surface, timeout: .seconds(1)), acpmux: acpmux), // timeout: a local process read; with no answer the hand-off's terminal shows and stays
                          tabs.terminalHandOffs[key]?.tab == made else {
                        if invocation.allowsViewChange { _ = services.revealTab(made) }
                        return nil
                    }
                    tabs.terminalHandOffs[key] = nil
                    // The route again, without the hand-off (Rust's): the same question, the same terminal.
                    let again = facts(tab, services: services).facts
                    guard case .resumeInTerminal(let harness, let session, let stopsWork)? = WindowRules().terminalChatToggle(again) else { return nil }
                    do {
                        if stopsWork, try asks(invocation, about: .stopsWork, on: tab, services: services) { return nil }
                        let plan = try handOver(harness: harness, session: session, chat: (pane, id), tab: tab, stopsWork: stopsWork && invocation.isConfirmed,
                                                waits: TerminalChatRules.waits(busy: again.busy, backgroundWork: again.backgroundWork, stops: stopsWork && invocation.isConfirmed, turn: services.agentLanes.turnOpen(of: tabs.session(of: tab.id))), invocation: invocation, services: services)
                        if let typed = plan.typed { return await typed() }
                        return await opened(plan.open(), key: key, run: tabs.session(of: tab.id) ?? "", services: services)
                    } catch let refusal as ActionFailure { return "\(refusal.message)" } catch { return ActionWorkFailure("switch to terminal", error) }
                }
            }
            if let made, invocation.allowsViewChange { _ = services.revealTab(made) }
            return .done
        case .resumeInTerminal(let harness, let session, let stopsWork)?:
            // Background work ends with the chat's agent: the person says so first, or the hand-off waits for it.
            if stopsWork, try asks(invocation, about: .stopsWork, on: tab, services: services) { return .done }
            return try resume(harness: harness, session: session, chat: (pane, id), tab: tab, stopsWork: stopsWork && invocation.isConfirmed,
                              waits: TerminalChatRules.waits(busy: read.facts.busy, backgroundWork: read.facts.backgroundWork, stops: stopsWork && invocation.isConfirmed, turn: services.agentLanes.turnOpen(of: tabs.session(of: tab.id))), invocation: invocation, services: services)
        case .toTerminal?:
            if let key { tabs.terminalHandOffs[key] = nil } // a terminal reports the session: any hand-off is over
            // Showing it is a view change; a headless run leaves the user's focus alone.
            guard invocation.allowsViewChange else { return .done }
            // The terminal it places is the one it shows first: a live one (its view is built).
            let live = terminals.filter { services.cache.existingTerminal($0) != nil }, order = live + terminals.filter { !live.contains($0) }
            // One tab: a chat that shows while a terminal holds its conversation (opened again from the history) gives
            // its place back to that terminal, and so does the chat that follows the terminal its own hand-off opened.
            // A pair's chat stays, and a chat that runs its conversation itself (`TerminalChatRules.closesChat`).
            let follows = tabs.session(of: tab.id).flatMap { services.agentLanes.lane($0) }?.watches == true, holder = key.flatMap { tabs.terminalChat.holders[$0] }
            let held = read.facts.held
            // Its own hand-off's terminal can keep the session's report after its agent ended (an app restart keeps the
            // record, and no fact of the tab says so): the chat's tab goes only once that terminal's daemon says that a
            // program runs there. Before, the chat's tab closed onto a bare shell.
            let its = held || !TerminalChatRules.closesChat(held: false, watches: follows, shows: order.first, holder: holder?.tab) ? nil
                : holder.flatMap { liveTerminal($0.tab, onMachine: $0.machine, services: services) }
            let runs = its.map { its in { @MainActor @Sendable in
                if await its.connection.readProcessInfo(its.surface, timeout: .seconds(1))?.runningProgram != nil { pane.close([id]) } // timeout: a local process read; with no answer the chat's tab stays open
            } }
            return try swap(placing(chat: tab.id, terminal: order.first, services), toTerminal: true, then: runs) {
                guard order.contains(where: { services.revealTab($0) }) else { return false }
                if held { pane.close([id]) }
                return true
            }
        case .toChat(let harness, let session, let takesOver, let cutsTurn)?:
            tabs.terminalHandOffs["\(harness):\(session)"] = nil // the terminal reports the session
            // A chat that takes the conversation over runs it: never a View Only watch.
            let adopt = AgentPaneAdopt(harness: harness, agentSessionId: session, watch: watches && !takesOver ? true : nil)
            // A tab that already resumes this session is shown instead of a duplicate.
            let existing = services.agentTabs.tab(resuming: adopt) ?? chat(running: session, services: services)
            if takesOver {
                // The turn the terminal's agent runs ends with it: the person says so first.
                if cutsTurn, try asks(invocation, about: .cutsTurn, on: asker ?? tab, services: services) { return .done } // over the chat that asks
                // A chat that could follow this terminal does, when the terminal's agent runs work of its own (Rust's route for a busy one).
                // As before Switch to Chat asked: work below opens the chat beside the terminal, with no question.
                var busy = read.facts; busy.busy = true; busy.asksBack = asked
                let follows = if case .toChat(_, _, false, _)? = WindowRules().terminalChatToggle(busy) { true } else { false }
                // Whether the chat can follow this terminal at all (Rust's route for an idle agent nobody asks back): such a chat
                // opens as the terminal's watch first, then takes over (acpmux ends a terminal on adopt only where one process runs it).
                var alone = read.facts; alone.asksBack = false; alone.ownTerminal = false; alone.busy = false
                let watchesFirst = if case .toChat(_, _, false, _)? = WindowRules().terminalChatToggle(alone) { true } else { false }
                return try takeOver(adopt, existing: existing, terminal: tab, in: pane, invocation: invocation, services: services,
                                    follows: follows, watchesFirst: watchesFirst, asker: asker)
            }
            // Two tabs from here: the terminal reads as itself beside the chat that follows it (`TerminalChatTabs.faces`).
            tabs.terminalChat.dropFace(tab.surface)
            if let existing {
                guard invocation.allowsViewChange else { return .done }
                return try swap(placing(chat: existing, terminal: tab.id, services), toTerminal: false) { _ = services.revealTab(existing); return true }
            }
            // The chat whose tab this terminal replaced still follows it: that chat comes back beside it, not a second one.
            if let run = chatRun(of: adopt, services: services), services.agentLanes.lane(run)?.watches == true {
                _ = tabs.openTab(in: pane, session: run, then: NewTabSlot.placing(after: tab, services: services, then: nil as (@MainActor (String) -> Void)?))
                return .done
            }
            let pending = try openChat(adopt, cwd: tab.cwd, in: pane, services: services)
            return .applied(result: {
                do { _ = try await pending.value(); return .success([:]) } catch is CancellationError {
                    return .success([:]) // the person closed the tab first
                } catch { return .failure(ActionWorkFailure("open terminal as chat", error)) }
            })
        }
    }

    /// Opens the chat tab that adopts `adopt` in `pane` and shows it now; the registry reports a failed open.
    static func openChat(_ adopt: AgentPaneAdopt, cwd: String?, in pane: PaneController, services: AppServices) throws -> AgentTabPending {
        let seed = AgentPaneSeedSource(AgentPaneSeed(cwd: cwd, adopt: adopt))
        do {
            let pending = try services.agentTabs.open(in: pane.pane.handle, of: pane.daemon, seed: seed, adopt: adopt)
            pane.selectWhenReported(surface: pending.surface)
            return pending
        } catch let refusal as AgentTabRefusal {
            throw ActionFailure(message: refusal.message)
        }
    }

    /// Toggle Terminal and Chat's facts about `tab` for the Rust route (the action and its right-click row alike), with the
    /// chat's adopted session (`key`, `harness:agentSessionId`) and the live terminals running it, best first.
    /// `membership`: only the tab's kind and its session (hibernation's pairing, read on every switch): the running
    /// terminals, the turn and the hand-off would walk every machine's agents there. The right-click row reads them all.
    static func facts(_ tab: TabModel, services: AppServices, membership: Bool = false)
        -> (facts: WindowRules.ToggleFacts, key: String?, terminals: [String]) {
        let tabs = services.agentTabs, terminal = tab.kind == .pty
        let adopted = terminal ? nil : chatSession(of: tab, services: services), key = adopted.map { "\($0.harness):\($0.agentSessionId)" }
        // A terminal with no agent report that a hand-off opened still is its conversation's tab (the agent quit there by
        // itself): it names that conversation, so Switch to Chat brings the chat back.
        // The same holds before its agent has named a session (it reports only its process until its first hook), for
        // an agent of that conversation's harness: the row is there from the terminal's first moment.
        // An agent the daemon found by its screen names its process (`pid:<n>`), not a session, and it replaces the
        // hand-off's own report once the agent draws a turn (Antigravity 1.5.23): the route says whether a report
        // names a session a chat can open (Rust's `tabs::terminal_chat`).
        var handed: (harness: String, session: String)?
        let named = if case .adopt? = WindowRules().terminalChat(agent: tab.agent?.agent, session: tab.agent?.harnessSessionID) { true } else { false }
        let made = terminal ? tabs.terminalChat.conversation(heldBy: tab.id, machine: tabs.daemonListing(tab)?.machineID) : nil
        if !named, let made, tab.agent.map({ WindowRules().agentHarness($0.agent) == WindowRules().agentHarness(made.harness) }) ?? true { handed = made }
        var facts = WindowRules.ToggleFacts(terminal: terminal, chat: !terminal && tabs.isAgentTab(tab.id),
                                            agent: terminal ? handed?.harness ?? tab.agent?.agent : adopted?.harness,
                                            session: terminal ? handed?.session ?? tab.agent?.harnessSessionID : adopted?.agentSessionId, // a terminal's: its agent's report
                                            cannotStartTerminal: !terminal && (tabs.session(of: tab.id) == nil // a remote chat's run: not ours
                                                || tabs.remoteMachineID(of: tab.id) != nil || QuitAgents.known(services) == .some(nil)), handsOver: !terminal) // known to have none: no signature check here (hang 40be171618); a terminal's below
        if terminal {
            // A turn the terminal's agent runs, and whether this Mac's acpmux can end that agent (TerminalChatHandOff).
            facts.busy = tab.agent.map { $0.state == .working || $0.state == .blocked } ?? false
            facts.handsOver = endsAgent(of: tab, services: services)
            // The conversation's one tab: the terminal its chat's hand-off opened, for the session it names.
            facts.ownTerminal = made.map { $0.session == facts.session && WindowRules().agentHarness(facts.agent ?? "") == WindowRules().agentHarness($0.harness) } ?? false
        }
        guard !membership, let adopted else { return (facts, key, []) }
        let reporting = DeepLink.agentTabs(harness: adopted.harness, session: adopted.agentSessionId, adopted: nil,
                                           harnessSessions: services.machines.daemons.flatMap(\.store.reachableAgentHarnessSessions).filter { $0.tab != tab.id })
        let holder = key.flatMap { tabs.terminalChat.holders[$0] }
        var terminals = TerminalChatRules.holderFirst(reporting, holder: holder?.tab)
        let handOff = key.flatMap { tabs.terminalHandOffs[$0] }
        let lane = tabs.session(of: tab.id).flatMap { services.agentLanes.lane($0) }
        // A held chat's terminal is the one its hand-off opened, also while that terminal's agent names no session
        // (it reports only its process until its first hook): the chat shows that terminal, and resumes nothing twice.
        if lane?.heldByTerminal == true, let holder, !terminals.contains(holder.tab),
           liveTerminal(holder.tab, onMachine: holder.machine, services: services) != nil { terminals.insert(holder.tab, at: 0) }
        facts.running = !terminals.isEmpty
        facts.busy = tab.agentSession.map(turnOpen) ?? false
        facts.backgroundWork = lane?.workingBelow ?? false
        facts.held = lane?.heldByTerminal ?? false
        facts.handOff = handOff
        facts.handOffOpen = handOff.flatMap { made in made.tab.flatMap { id in made.machine.flatMap { services.locateTab(id, onMachine: $0) } } } != nil // its own machine's
        facts.now = Date().timeIntervalSince1970
        return (facts, key, terminals)
    }

    /// The facts the switch itself reads (``facts(_:services:membership:)``, all of them). On a terminal, Switch to Chat (`asksBack`) asks
    /// for the conversation (`asksBack`): the chat takes the terminal's place (user 2026-12-04: "it should simply replace
    /// the terminal/chat with the opposite"), also on a terminal the person started the agent in, as its own chat's Take
    /// Over does (`mode: chat`; ``takeBack(_:chat:holder:context:watches:)`` runs the switch from the terminal). Rust's
    /// route takes over then, with the question for a turn that cuts. A terminal whose agent this Mac cannot end (another
    /// machine's: `handsOver` false) still shows its chat beside it.
    static func switchFacts(_ tab: TabModel, services: AppServices, asksBack: Bool = true) -> (facts: WindowRules.ToggleFacts, key: String?, terminals: [String]) {
        var read = facts(tab, services: services)
        read.facts.asksBack = asksBack && tab.kind == .pty
        return read
    }

    /// Chat `tab`'s session: the outside one it adopted, else (started here) its acpmux run's conversation (its lane's `agentSessionId`), else the run.
    /// A tab opened on a run does not name its harness in its record at first, and one that came back unselected (a
    /// refused hand-off's) never did: its run's lane names it, as for the tab's mark (`TabTitleResolver.chatMark`).
    static func chatSession(of tab: TabModel, services: AppServices) -> AgentPaneAdopt? {
        services.agentTabs.adoption(of: tab.id) ?? tab.agentSession.flatMap { ref in services.agentTabs.session(of: tab.id).flatMap { run in
            let lane = services.agentLanes.lane(run)
            return ((ref.harness ?? "").isEmpty ? lane?.harness : ref.harness).map { AgentPaneAdopt(harness: $0, agentSessionId: lane?.agentSession ?? run) }
        } }
    }

    /// Whether the action does something on `tab`, so its right-click offers it (``PaneController/contextMenu(for:)``): half of a
    /// live terminal and chat pair, or a chat a new terminal can resume (user 2026-12-02: Switch to Terminal on every chat that
    /// can go to one; before, a chat no terminal ran offered none, Leo 2026-11-17). One walk per right-click, as the key's own.
    /// Whether a terminal of this app runs chat `tab`'s conversation now (Rust's route for the chat: it shows that
    /// terminal). The chat that follows it then takes over through the app (``takeBack(_:chat:holder:context:watches:)``).
    static func runsInTerminal(_ tab: TabModel, services: AppServices) -> Bool {
        if case .toTerminal? = WindowRules().terminalChatToggle(facts(tab, services: services).facts) { true } else { false }
    }

    static func offersToggle(on tab: TabModel, services: AppServices) -> Bool {
        offersToggle(WindowRules().terminalChatToggle(facts(tab, services: services).facts))
    }

    /// Whether the route's answer `route` shows the toggle, as cmux-window-rules `TerminalChatToggle::shows_toggle` answers it.
    static func offersToggle(_ route: WindowRules.TerminalChatToggle?) -> Bool {
        switch route {
        case .notAgentTab?, .noSession?, .unsupportedHarness?, .noTerminal?, .busy?, nil: false
        case .toChat?, .toTerminal?, .handingOff?, .resumeInTerminal?: true
        }
    }

    /// The chat tab started in cmux whose acpmux run holds harness session `session` (its lane's `agentSessionId`):
    /// such a chat adopted nothing, so ``AgentTabs/tab(resuming:)`` misses it, and a Toggle from the terminal its
    /// hand-off made would open a second chat of the same session instead of showing it.
    private static func chat(running session: String, services: AppServices) -> String? {
        services.agentLanes.lanes.values.lazy.filter { $0.agentSession == session }
            .compactMap { services.agentTabs.tab(showing: $0.id) }.first
    }

    /// A swap of a pair lands at the same turn in the other view with the unsent draft (``TerminalChatPlacing``, Rust's
    /// `tabs::place` and `tabs::draft`): the face about to show moves first, then `reveal` shows it; at once when nothing moves.
    /// `after`: what runs once the face shows (the read of a terminal's daemon that says whether the chat's tab goes).
    private static func swap(_ placing: TerminalChatPlacing, toTerminal: Bool, then after: (@MainActor @Sendable () async -> Void)? = nil,
                             reveal: @escaping @MainActor @Sendable () -> Bool) throws -> ActionEffect {
        if after == nil, placing.settled(toTerminal: toTerminal) { if reveal() { return .done }; throw ActionFailure(message: MiscHandlerStrings.terminalChatNoTerminal) }
        // action-wait-allow: the chat page (its own process) names its turn before either face shows, 60 ms at most in all; `after` reads the terminal's own daemon once the face shows (a local read, 1 s at most)
        return .waiting(.externalProcess) {
            if !placing.settled(toTerminal: toTerminal) { await placing.swap(toTerminal: toTerminal) }
            guard reveal() else { return "\(MiscHandlerStrings.terminalChatNoTerminal)" }
            await after?()
            return nil
        }
    }

    private static func placing(chat: String?, terminal: String?, _ services: AppServices) -> TerminalChatPlacing {
        TerminalChatPlacing(chat: chat.flatMap { services.agentTabs.existingView($0) }.map(AgentPaneTogglePlace.init),
                            terminal: terminal.flatMap { services.cache.existingTerminal($0)?.session })
    }

    /// Whether chat `ref` has a turn open: working, or waiting on a permission or a question.
    private static func turnOpen(_ ref: AgentSessionRef) -> Bool {
        let store = AgentTurnStateStore.shared
        return store.state(for: ref) == .needsInput || store.isWorking(ref, isChatMachine: { _ in false })
    }

    /// A chat no terminal runs, mid-turn or not: a new terminal in the chat's place (right after its tab) shows at
    /// once and runs `acpmux resume-here <run>` (cmux-tui `acpmux/src/cli/resume_here.rs`). That command prints the
    /// conversation, shows the running turn, waits for it to end (never cut off), then acpmux hands the conversation
    /// over (`_acpmux/release_to_watch`) and the terminal runs the harness's resume command. The chat's tab closes
    /// once the terminal holds the conversation (``replaces(chat:run:with:onMachine:services:)``): one tab, two faces.
    /// `stopsWork`: the person agreed that the agent's background work ends with it, so the hand-off does not wait for it.
    private static func resume(harness: String, session: String, chat: (pane: PaneController, id: StripTabID), tab: TabModel,
                               stopsWork: Bool, waits: Bool, invocation: ActionInvocation, services: AppServices) throws -> ActionEffect {
        let plan = try handOver(harness: harness, session: session, chat: chat, tab: tab, stopsWork: stopsWork, waits: waits, invocation: invocation, services: services)
        // action-wait-allow: the terminal's own daemon says what runs in it first (a local read, 1 s at most): the resume line is typed only at its shell
        if let typed = plan.typed { return .waiting(.externalProcess, typed) }
        let work = plan.open(), key = "\(harness):\(session)"
        if work.isEmpty { throw ActionFailure(message: MiscHandlerStrings.terminalChatNoPane) }
        let run = services.agentTabs.session(of: tab.id) ?? ""
        return .applied(result: {
            if let failure = await opened(work, key: key, run: run, services: services) { return .failure(failure) }
            return .success([:])
        })
    }
}

/// The two faces of a pair, as a swap reads and moves them (``TerminalChatPlacing``).
extension TerminalSession: TogglePlaceTerminal {}
extension AgentPaneTogglePlace: TogglePlaceChat {}
