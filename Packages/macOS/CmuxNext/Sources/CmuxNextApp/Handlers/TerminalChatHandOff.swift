import CmuxNextActions
import CmuxNextAgentLanes
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextTabs
import CmuxNextWakeups
import CmuxNextWindowRules
import Foundation
import os

/// Why a take over failed, with acpmux's own words (the person reads them in their language, `refusal(_:)`).
private let takeOverLog = Logger(subsystem: "com.cmuxterm.app.next", category: "terminal-chat")

/// The parts of Toggle Terminal and Chat that hand a conversation over instead of sharing it, and the two
/// questions it asks. The rule is Rust's (cmux-window-rules `tabs::terminal_chat_toggle`: `takesOver`, `cutsTurn`,
/// `stopsWork`) and the hand-off is acpmux's (`hub/terminal_owner.rs`, `hub/release_to_watch.rs`); this file reads
/// the terminal's agent process, shows the question and sends the request.
///
/// A switch asks only when it would lose work, and only then:
/// - Switch to Chat on a terminal whose chat cannot follow it (Antigravity: one process runs a conversation) while
///   its agent runs a turn: the turn stops. An idle agent hands over with no question.
/// - Switch to Terminal on a chat whose agent runs work in the background (a process, a subagent): that work ends
///   with the agent. A chat with none hands over with no question, mid-turn too (the terminal waits for the turn).
extension TerminalChatHandler {
    /// What a switch would lose.
    enum Loss {
        /// The turn the terminal's agent runs.
        case cutsTurn
        /// The work the chat's agent runs in the background.
        case stopsWork
        /// A process the terminal's idle agent started and still runs (acpmux `terminal.works_below`).
        case endsWork
    }

    /// Asks the person about `loss` before the switch on `tab`. True: the question is up and the switch runs again,
    /// confirmed, when they agree (so this run does nothing more). False: nothing to ask, the run goes on.
    /// A scripted run is never asked: it passes `confirm: true` to stop a turn, and without it a chat's
    /// background work is waited for, which loses nothing.
    static func asks(_ invocation: ActionInvocation, about loss: Loss, on tab: TabModel, services: AppServices) throws -> Bool {
        if invocation.isConfirmed { return false }
        if services.registry.isCapturingRefusal {
            guard loss == .cutsTurn else { return false }
            throw ActionFailure(message: ActionRegistry.confirmationRequiredReason(for: PaneController.terminalChatToggle))
        }
        question(about: loss, invocation, on: tab, services: services)
        return true
    }

    /// Shows the question about `loss` over `tab`'s chat (else its window). The switch runs again, confirmed, when the person agrees.
    static func question(about loss: Loss, _ invocation: ActionInvocation, on tab: TabModel, services: AppServices) {
        let (title, body) = switch loss {
        case .cutsTurn: (MiscHandlerStrings.terminalChatCutsTurnTitle, MiscHandlerStrings.terminalChatCutsTurnBody)
        case .stopsWork: (MiscHandlerStrings.terminalChatStopsWorkTitle, MiscHandlerStrings.terminalChatStopsWorkBody)
        case .endsWork: (MiscHandlerStrings.terminalChatEndsWorkTitle, MiscHandlerStrings.terminalChatEndsWorkBody)
        }
        let prompt = DestructiveConfirmation.Prompt(title: title, body: body, button: MiscHandlerStrings.terminalChatStopAndSwitch, returnConfirms: false)
        // Over the chat alone when it is the tab asked about: the rest of the window keeps working.
        let chat = services.agentTabs.existingView(tab.id)
        DestructiveConfirmation.present(prompt, in: chat?.window ?? services.windows.active?.window, scope: chat.map { .tab($0) }) { agreed in
            if agreed { services.registry.perform(PaneController.terminalChatToggle, invocation: invocation.confirmed()) }
        }
    }

    /// What a take over that acpmux refused because the terminal's agent still runs a process it started
    /// (`terminal.works_below`) answers: the person is asked (nil: the question is up, and the switch runs again,
    /// confirmed, when they agree). A scripted run is told to confirm.
    static func worksBelow(_ invocation: ActionInvocation, scripted: Bool, on tab: TabModel, services: AppServices) -> ActionWorkFailure? {
        if scripted { return "\(ActionRegistry.confirmationRequiredReason(for: PaneController.terminalChatToggle))" }
        question(about: .endsWork, invocation, on: tab, services: services)
        return nil
    }

    /// Whether this Mac's acpmux can end the agent terminal `tab` runs: the terminal is this Mac's own (acpmux
    /// signals only a process here) and the app runs an acpmux.
    static func endsAgent(of tab: TabModel, services: AppServices) -> Bool {
        services.machines.daemons.contains { $0.isLocal && $0.store.tab(idOrResource: tab.id) === tab } && QuitAgents.known(services) != .some(nil) // a fact: no signature check (hang 40be171618)
    }

    /// Switch to Chat on a terminal whose chat cannot follow it. The chat takes the conversation: acpmux ends the
    /// terminal's agent, named by its process as the terminal's daemon reads it now, and only then loads the
    /// conversation, with the turns the terminal ran. `existing`: the open chat tab that handed the conversation to
    /// this terminal, which shows again in place of a second chat.
    ///
    /// The conversation has one tab (user 2026-12-03: "replace the chat tab with the terminal tab and vice versa").
    /// A chat whose terminal took its place has no tab: its run takes the conversation back first, then its tab opens
    /// in the terminal's place. The terminal's tab closes, also when its agent quit there before and it is back at its
    /// shell (user 2026-12-03: "we also need to make sure we delete the old tab"), and also a terminal the person
    /// started the agent in (user 2026-12-04: "it should simply replace the terminal/chat with the opposite"): there
    /// only once its agent has ended, so a refused take over leaves the terminal running it.
    /// `watchesFirst`: the chat can follow the terminal (Claude Code, Codex), so with no chat of the conversation yet it opens
    /// as the terminal's watch first and then takes over (acpmux ends a terminal on adopt only where one process runs it).
    /// `follows`: the chat can follow the terminal instead (Claude Code, Codex). When its agent turns out to run work
    /// of its own (a process it started: only acpmux reads that), nothing ends and nobody is asked: the chat shows
    /// beside the terminal and follows it.
    static func takeOver(_ adopt: AgentPaneAdopt, existing: String?, terminal tab: TabModel, in pane: PaneController,
                         invocation: ActionInvocation, services: AppServices, follows: Bool = false, watchesFirst: Bool = false,
                         asker: TabModel? = nil) throws -> ActionEffect {
        guard let acpmux = QuitAgents.environment(services) else { throw ActionFailure(message: MiscHandlerStrings.terminalChatTakeOverFailed) }
        let (surface, connection, cwd) = (tab.surface, pane.daemon.connection, tab.cwd)
        let tabs = services.agentTabs, key = "\(adopt.harness):\(adopt.agentSessionId)"
        let own = tabs.terminalChat.holders[key] == TerminalChatTabs.Holder(tab: tab.id, machine: pane.daemon.machineID)
        let scripted = services.registry.isCapturingRefusal, confirmed = invocation.isConfirmed
        // A terminal whose shell is gone (it exited, or its daemon did) runs no agent: there is no process to name or end.
        let gone = tab.dead
        // The terminal's tab goes once the chat has the conversation and its tab is there. The conversation has one tab.
        // Set once the terminal's close is this switch's or a later wait's (`closesWhenOver`): the strip's hold stays for it.
        // An adopt's hold is short: a refused adopt says so in its chat, and its terminal must show again soon.
        let closing = Once(), hold = NewTabSlot.Hold(limit: takenLimit), adoptHold = NewTabSlot.Hold(limit: adoptHoldLimit)
        let closesTerminal = { @MainActor in
            closing.done = true
            tabs.terminalChat.dropFace(surface)
            guard services.locateTab(model: tab) != nil else { return }
            tabs.terminalChat.holders[key] = nil
            tabs.terminalLineBefore[tab.id] = nil
            pane.close([StripTabID(tab.id)])
        }
        // The chat's tab takes the cell of a terminal that goes: one tab that changes its content, no second tab that
        // opens beside it and no close (user 2026-12-03: "a more seamless change of tabs"). Asked right before the chat's tab opens.
        let slot = { @MainActor () -> (@MainActor (String) -> Void)? in
            NewTabSlot.placing(replacing: tab.id, onMachine: pane.daemon.machineID, services: services, then: { (_: String) in closesTerminal() })
        }
        // action-wait-allow: the terminal's own daemon names the agent's process first (a local read, 1 s at most): no chat may load a conversation its terminal still runs
        return .waiting(.externalProcess) {
            // One take over of a conversation at a time: a second switch before the first has its answer opened a second
            // tab on the chat's run.
            guard tabs.terminalChat.begins(key) else { return nil }
            defer { tabs.terminalChat.ends(key) }
            // A terminal that stays (refused, beside its chat, or the chat did not start) shows again in the strip.
            defer { if !closing.done { hold.release(); adoptHold.release() } }
            let info = gone ? nil : await connection?.readProcessInfo(surface, timeout: .seconds(1)) // timeout: a local daemon read of the terminal's foreground process; no answer means no agent, and the switch says so
            guard gone || info?.foregroundPid != nil else { return "\(MiscHandlerStrings.terminalChatNoAgentProcess)" }
            // The hand-off still waits in its terminal (`acpmux resume-here`, for the chat's turn): no agent runs the
            // conversation there, so nothing is taken. The wait ends with its terminal, and the chat shows as it is.
            if own, let info, TerminalProcessInfoRequest.runsResume(info, acpmux: acpmux.executable) {
                tabs.terminalHandOffs[key] = nil
                // The wait is interrupted first (Ctrl-C, written only while it is still the program in front): acpmux
                // drops a release whose terminal is gone, so the chat's agent is not stopped when its turn ends.
                if let waiting = info.foregroundExecutable { _ = try? await connection?.send(surface, bytes: Data([0x03]), expectForeground: waiting) }
                if let existing {
                    if invocation.allowsViewChange { _ = services.revealTab(existing) }
                    closesTerminal()
                } else if let run = chatRun(of: adopt, services: services) {
                    _ = tabs.openTab(in: pane, session: run, then: slot())
                }
                return nil
            }
            let over = gone || TerminalProcessInfoRequest.runsNoAgent(info, reported: tab.agent?.state, reports: tab.agent != nil)
            // A process the agent started ends with it only when the person agreed (acpmux asks back: `terminal.works_below`).
            let ends = over ? nil : info?.foregroundPid.map { AgentPaneAdopt.EndsTerminal(pid: $0, stopsWork: confirmed) }
            // No chat of this Mac has the conversation (the person started the agent in this terminal), and the chat can follow
            // it (Claude Code, Codex): acpmux ends no terminal on such an adopt (`hub/adoption.rs`, only where one process runs
            // a conversation). The chat opens as its watch in the terminal's place, then takes the conversation over below
            // like any chat that follows its terminal: the terminal's agent ends, and its tab closes once the chat has it.
            var watched: String?
            // A terminal whose agent is over has nothing to watch: its chat adopts the conversation below, and the terminal closes.
            if watchesFirst, !over, existing == nil, chatRun(of: adopt, services: services) == nil {
                var watch = adopt
                watch.watch = true
                do {
                    // The terminal stays out of the strip until it closes behind the chat, not only for the chat's first seconds.
                    let placed = NewTabSlot.placing(replacing: tab.id, onMachine: pane.daemon.machineID, services: services, hold: hold,
                                                    then: nil as (@MainActor (String) -> Void)?)
                    let key = try await openChat(watch, cwd: cwd, in: pane, services: services).value().key
                    placed?(key)
                    let lanes = services.agentLanes
                    let watching: @MainActor @Sendable () -> Bool = { tabs.session(of: key).flatMap { lanes.lane($0) }?.watches == true }
                    // task-owner: this switch; event-driven (Observation of the chat's lane), ended by it or by the limit
                    await ObservationDeadline(owner: "terminal-chat.watching").until(watching, limit: takenLimit)
                    // A chat that did not start says why itself, beside the terminal that still runs the conversation.
                    guard watching() else { return nil }
                    watched = key
                } catch is CancellationError {
                    return nil // the person closed the tab first
                } catch let failure as ActionFailure {
                    return "\(failure.message)"
                } catch { return ActionWorkFailure("open terminal as chat", error) }
            }
            let chat = existing ?? watched
            // The run of the chat that handed the conversation over: its open tab's, else (the terminal took the tab's place) by its lane.
            let run = chat.map { tabs.session(of: $0) } ?? chatRun(of: adopt, services: services)
            guard chat != nil || run != nil else {
                // No chat of this Mac has the conversation, and only one process runs it (Antigravity): a new chat adopts it in
                // the terminal's place. Its own adopt ends the terminal's agent, and says so itself when it cannot; the
                // terminal's tab closes only once that agent is over, so a refused adopt leaves it running the conversation.
                var adopt = adopt
                adopt.endsTerminal = ends
                do {
                    let placed = NewTabSlot.placing(replacing: tab.id, onMachine: pane.daemon.machineID, services: services, hold: adoptHold, then: { (_: String) in
                        if over { return closesTerminal() }
                        closing.done = true // the wait below closes it, or shows it again
                        closesWhenOver(tab, in: pane, services: services, then: closesTerminal, stays: adoptHold.release)
                    })
                    placed?(try await openChat(adopt, cwd: cwd, in: pane, services: services).value().key)
                    return nil
                } catch is CancellationError {
                    return nil // the person closed the tab first
                } catch let failure as ActionFailure {
                    return "\(failure.message)"
                } catch { return ActionWorkFailure("open terminal as chat", error) }
            }
            // An open chat shows at once and takes its conversation back behind it.
            if let existing = chat, invocation.allowsViewChange { _ = services.revealTab(existing) }
            // A chat with no run yet has nothing to take: it still starts, or waits for the person (a folder to trust), and says
            // so itself. Nothing ends before it can load the conversation.
            guard let run else { return nil }
            guard let line = await AcpmuxPersonLine.open(acpmux, deadline: .seconds(30)) else {
                takeOverLog.error("switch to chat: no acpmux line for the take over")
                return "\(MiscHandlerStrings.terminalChatTakeOverFailed)"
            }
            defer { line.close() }
            let params: [String: Any] = ends.map { ["sessionId": run, "endsTerminal": $0.params] } ?? ["sessionId": run, "endsOwner": true, "stopsWork": confirmed]
            // The chat's tab comes back in the terminal's place, on the run that has the conversation again. An open one stays.
            let once = Once(), lookBefore = tabs.terminalChat.look(on: surface)
            let restores = { @MainActor in tabs.terminalChat.put(back: lookBefore, on: surface) }
            let shows = { @MainActor in
                guard !once.done else { return }
                once.done = true
                // An open chat's tab stays and the terminal's goes. One the person closed meanwhile (the agent's end
                // takes seconds) comes back in the terminal's place: the conversation never ends with no tab.
                if let existing = chat, tabs.listTabsScoped().contains(where: { $0.key == tabs.resolve(existing) }) { return closesTerminal() }
                // Refused, now or by the daemon: the registry says why, and the terminal stays, as it was.
                if !tabs.openTab(in: pane, session: run, then: slot(), failed: restores) { restores() }
            }
            // A terminal that goes reads as it does now until the chat's tab takes its cell: its agent ends first, and its
            // own title is its folder from then (`TerminalChatTabs.faces`).
            if chat == nil, let shown = pane.stripModel.tab(StripTabID(tab.id)) {
                tabs.terminalChat.keep(TerminalChatTabs.Face(title: shown.title, icon: shown.icon, machine: pane.daemon.machineID), on: surface)
            }
            // It comes as soon as acpmux has taken the conversation from the terminal (the run is no longer held), not when
            // the chat's agent has loaded it: a harness can take seconds to load a conversation, and the chat shows that itself.
            // Only for a run that is held now: one that runs its conversation already is free before acpmux has
            // ended or refused anything, and the chat's tab took the place of a terminal that still ran a program.
            let lanes = services.agentLanes, wasHeld = lanes.lane(run)?.watches == true
            let free: @MainActor @Sendable () -> Bool = { wasHeld && lanes.lane(run)?.watches == false }
            // task-owner: this switch; event-driven (Observation of the run's lane), ended by it or by the limit
            // main-hop-allow: the action's effect already ran in its turn; this only waits beside the take over's call.
            // Each wakeup is one lane lookup, and the wait ends with the call's answer or at `takenLimit`.
            let early = Task { @MainActor in
                await ObservationDeadline(owner: "terminal-chat.taken").until(free, limit: takenLimit)
                if !Task.isCancelled, free() { shows() }
            }
            let answered = await line.call("_acpmux/watch_take_over", params) != nil
            early.cancel()
            // The answer's meaning for the tabs is one rule (`TerminalChatRules.taken`).
            switch TerminalChatRules.taken(answered: answered, shown: once.done, reason: line.lastErrorReason, wasHeld: wasHeld, over: over, follows: follows) {
            case .inPlace: shows()
            case .beside:
                tabs.terminalChat.dropFace(surface) // two tabs from here: the terminal reads as itself beside its chat
                if let existing = chat { if invocation.allowsViewChange { _ = services.revealTab(existing) } } else {
                    _ = tabs.openTab(in: pane, session: run, then: NewTabSlot.placing(after: tab, services: services, then: nil as (@MainActor (String) -> Void)?))
                }
            // A refused take over changes nothing: the terminal keeps the conversation, its tab and its look.
            case .asks:
                restores()
                return worksBelow(invocation, scripted: scripted, on: asker ?? tab, services: services)
            case .refused:
                restores()
                takeOverLog.error("switch to chat: acpmux refused the take over: \(line.lastErrorReason ?? "no reason", privacy: .public): \(line.lastError ?? "no answer", privacy: .public)")
                return "\(refusal(line.lastErrorReason))"
            }
            return nil
        }
    }

    /// How long a switch watches for acpmux to take the conversation from the terminal, so the chat's tab can come
    /// before the take over's answer.
    static let takenLimit: Duration = .seconds(60)

    /// How long the strip keeps out a terminal whose agent a chat's adopt ends (Antigravity: the end takes up to 8 s).
    static let adoptHoldLimit: Duration = .seconds(10)

    /// Closes terminal `tab` (`close`) once its agent is over: the new chat's adopt ended it (its report is done or gone,
    /// or the terminal's shell went). An agent that still runs at ``takenLimit`` keeps its terminal: the adopt was refused,
    /// and the chat says why beside it.
    /// The report alone never closes it (a report can go while the agent runs): its daemon's read must agree, as for a
    /// switch's own `over` (`TerminalProcessInfoRequest.runsNoAgent`). `stays` runs when the terminal stays.
    static func closesWhenOver(_ tab: TabModel, in pane: PaneController, services: AppServices, then close: @escaping @MainActor () -> Void,
                               stays: @escaping @MainActor () -> Void = {}) {
        let reportsOver: @MainActor @Sendable () -> Bool = {
            guard let (live, _) = services.locateTab(model: tab) else { return true }
            return TerminalChatRules.agentOver(dead: live.dead, reports: live.agent != nil, done: live.agent?.state == .done)
        }
        let (surface, connection) = (tab.surface, pane.daemon.connection), end = ContinuousClock.now.advanced(by: takenLimit)
        // task-owner: this switch; event-driven (Observation of the terminal's tab), ended by it or by the limit
        // main-hop-allow: the action's effect already ran in its turn (the chat is open); this only waits for the terminal's
        // agent to end, then closes its tab once. Each wakeup is one tab lookup plus, once its report says over, one
        // local process read (1 s at most); the wait ends at `takenLimit`.
        Task { @MainActor in
            while ContinuousClock.now < end {
                await ObservationDeadline(owner: "terminal-chat.over").until(reportsOver, limit: ContinuousClock.now.duration(to: end))
                guard reportsOver() else { break }
                guard let (live, _) = services.locateTab(model: tab) else { return } // closed meanwhile
                if live.dead { return close() }
                // A read that failed (no answer in 1 s, no connection) says nothing: the report alone never closes it.
                if let info = await connection?.readProcessInfo(surface, timeout: .seconds(1)), info.foregroundPid != nil, // timeout: a local process read; a failed read says nothing and the loop reads again at the tab's next change
                   TerminalProcessInfoRequest.runsNoAgent(info, reported: live.agent?.state, reports: live.agent != nil) { return close() }
                // The report went first while the agent runs: read again at the tab's next change, at most once a second.
                await ObservationDeadline(owner: "terminal-chat.over").until({ !reportsOver() }, limit: .seconds(1)) // timeout: a pace, not a gate: the next read waits for the tab's next change, at most a second
            }
            stays()
        }
    }

    /// One switch shows its chat once: when the conversation is taken, or at the take over's answer.
    @MainActor private final class Once { var done = false }

    /// This Mac's acpmux run that has conversation `adopt` (its lane's `agentSessionId`), the one a terminal holds
    /// first: the chat whose tab a hand-off's terminal replaced. Nil when no run of this Mac has it.
    static func chatRun(of adopt: AgentPaneAdopt, services: AppServices) -> String? {
        services.agentLanes.run(having: adopt.agentSessionId, harness: adopt.harness)
    }

    /// What a take back's answer means for the chat that asked: nil when it runs its conversation, taken now or its own
    /// already (`watch.not_watching`: its terminal's agent ended by itself first); else why not, in the person's language.
    static func failure(taken: Bool, reason: String?) -> String? {
        taken || reason == TerminalChatRules.notWatching ? nil : refusal(reason)
    }

    /// `mode: chat` on a chat: it asks for its conversation back from the terminal that holds it (the page's banner
    /// and a reply typed there, webviews direct.ts `takeOver`). It goes one way only: a chat that asks for itself
    /// never opens a terminal. The switch runs from the terminal that reports the session (`holder`), with that
    /// terminal's own question. With none (its agent has reported nothing yet, or its terminal is gone), acpmux
    /// ends the terminal agent it recorded at the hand-off (`endsOwner`), then the chat loads the conversation.
    static func takeBack(_ invocation: ActionInvocation, chat tab: TabModel, holder: String?, context: AppActionContext, watches: Bool) throws -> ActionEffect {
        let services = context.services
        let reporting = holder.flatMap { id in services.machines.daemons.lazy.compactMap { daemon in daemon.store.tab(idOrResource: id).map { (daemon, $0) } }.first }
        if let holder, let (daemon, terminal) = reporting,
           case .toChat? = WindowRules().terminalChatToggle(facts(terminal, services: services, membership: true).facts) {
            var back = invocation
            // `mode: chat` stays: on the terminal it says that its chat asks (`toggle`).
            (back.target, back.targetMachineID) = (ActionTargetRef(kind: .tab, id: holder), daemon.machineID)
            return try toggle(back, context: context, watches: watches, asker: tab)
        }
        guard let acpmux = QuitAgents.environment(services), let run = services.agentTabs.session(of: tab.id) else {
            throw ActionFailure(message: MiscHandlerStrings.terminalChatTakeOverFailed)
        }
        let scripted = services.registry.isCapturingRefusal, confirmed = invocation.isConfirmed
        // action-wait-allow: acpmux ends the terminal's agent before the chat loads the conversation (8 s at most for the agent to exit): no chat may load a conversation its terminal still runs
        return .waiting(.externalProcess) {
            guard let line = await AcpmuxPersonLine.open(acpmux, deadline: .seconds(30)) else {
                takeOverLog.error("take over: no acpmux line")
                return "\(MiscHandlerStrings.terminalChatTakeOverFailed)"
            }
            defer { line.close() }
            let taken = await line.call("_acpmux/watch_take_over", ["sessionId": run, "endsOwner": true, "stopsWork": confirmed]) != nil
            if !taken { takeOverLog.error("take over: acpmux refused: \(line.lastErrorReason ?? "no reason", privacy: .public): \(line.lastError ?? "no answer", privacy: .public)") }
            if !taken, line.lastErrorReason == TerminalChatRules.worksBelow { return worksBelow(invocation, scripted: scripted, on: tab, services: services) }
            return failure(taken: taken, reason: line.lastErrorReason).map { "\($0)" }
        }
    }

    /// Why acpmux refused a take over, in the person's language: by its reason (`data.reason`, acpmux
    /// `hub/terminal_owner.rs` and `adopt_live.rs`), never by its English message, which is written for its CLI.
    static func refusal(_ reason: String?) -> String {
        switch reason {
        case "terminal.still_runs": MiscHandlerStrings.terminalChatAgentStillRuns
        case .some(TerminalChatRules.worksBelow): MiscHandlerStrings.terminalChatWorksBelow
        case "terminal.not_agent": MiscHandlerStrings.terminalChatNoAgentProcess
        case "adopt.live": MiscHandlerStrings.terminalChatRunsElsewhere
        default: MiscHandlerStrings.terminalChatTakeOverFailed
        }
    }
}
