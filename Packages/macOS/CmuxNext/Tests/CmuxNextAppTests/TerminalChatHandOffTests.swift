import AppKit
import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextAgentLanes
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextTabs
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import CmuxNextWindowRules
import Foundation
import Testing

/// Toggle Terminal and Chat where the chat cannot follow the terminal (Antigravity: one process runs a conversation),
/// so the switch hands the conversation over (`TerminalChatHandOff.swift`). The route and its `takesOver`, `cutsTurn`
/// and `stopsWork` are Rust's (cmux-window-rules `tabs_tests.rs`), and the hand-off is acpmux's (its
/// `hub_integration/adopt.rs`); these hold what the app reads and sends.
@MainActor @Suite(.serialized)
struct TerminalChatHandOffTests {
    static let acpmux = AcpmuxEnvironment(executable: URL(fileURLWithPath: "/App/bin/acpmux"), home: URL(fileURLWithPath: "/tmp/acpmux home"),
                                          socketPath: "/tmp/acpmux.sock", daemonArguments: [], childEnvironment: [:])

    // The new terminal waits for the chat's background work unless the person agreed to stop it.
    @Test func onlyAConfirmedSwitchTellsTheNewTerminalToStopBackgroundWork() {
        let waits = TerminalChatTabs.resumeHere(Self.acpmux, run: "run-1")
        #expect(waits.contains(" resume-here "))
        #expect(!waits.contains("--stop-background"))
        #expect(TerminalChatTabs.resumeHere(Self.acpmux, run: "run-1", stopsWork: true) == waits + " --stop-background")
    }

    // acpmux ends only the process the app names, as the app saw it: the pid and the time of the read, so a request
    // sent again later never ends a process that took the pid since (acpmux `terminal_owner.rs` `took_the_pid`).
    @Test func theTerminalsAgentIsNamedByItsProcessAndTheTimeTheAppSawIt() throws {
        let ends = AgentPaneAdopt.EndsTerminal(pid: 4242, seenAt: Date(timeIntervalSince1970: 1_700_000_000.5))
        #expect(ends.params["pid"] as? Int == 4242)
        #expect(ends.params["seenMs"] as? Int == 1_700_000_000_500)
    }

    // acpmux signals the process an adopt names, so only the host names it. The page gets an adopt without it
    // (its reply and its handshake), and the relay writes the host's value beside `adopt` over anything the page
    // sent, there or inside `adopt`. Before: the page got the process with its adopt and sent it back, so a page
    // script could name any agent process for acpmux to end, with no gesture.
    @Test func onlyTheHostNamesTheTerminalAgentAnAdoptEnds() throws {
        let ends = AgentPaneAdopt.EndsTerminal(pid: 4242, seenAt: Date(timeIntervalSince1970: 1_700_000_000.5))
        let adopt = AgentPaneAdopt(harness: "antigravity", agentSessionId: "c-1", endsTerminal: ends)
        #expect(adopt.reply["endsTerminal"] == nil)
        let coded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(adopt)) as? [String: Any])
        #expect(coded["endsTerminal"] == nil && coded["agentSessionId"] as? String == "c-1")
        // The page names a process, in both places: the host's value wins.
        let forged: [String: Any] = ["pid": 1, "seenMs": 9_999_999_999_999, "stopsWork": true]
        var acpmux: [String: Any]? = ["adopt": adopt.reply.merging(["endsTerminal": forged]) { $1 }, "endsTerminal": forged]
        #expect(AcpmuxPathPolicy.stampEndsTerminal(&acpmux, of: adopt))
        #expect((acpmux?["endsTerminal"] as? [String: Any])?["pid"] as? Int == 4242)
        #expect((acpmux?["endsTerminal"] as? [String: Any])?["stopsWork"] == nil)
        #expect((acpmux?["adopt"] as? [String: Any])?["endsTerminal"] == nil)
        // A pane the app named no process for sends none, whatever the page wrote.
        var unnamed: [String: Any]? = ["adopt": adopt.reply, "endsTerminal": forged]
        #expect(AcpmuxPathPolicy.stampEndsTerminal(&unnamed, of: AgentPaneAdopt(harness: "antigravity", agentSessionId: "c-1")))
        #expect(unnamed?["endsTerminal"] == nil)
        // Another conversation the page adopts in that pane later ends no terminal's agent.
        var other: [String: Any]? = ["adopt": AgentPaneAdopt(harness: "antigravity", agentSessionId: "c-2").reply]
        #expect(!AcpmuxPathPolicy.stampEndsTerminal(&other, of: adopt))
        #expect(other?["endsTerminal"] == nil)
        // A start that adopts nothing gets none, and one with nothing of it is left as it is.
        var plain: [String: Any]? = ["harness": "antigravity"]
        #expect(!AcpmuxPathPolicy.stampEndsTerminal(&plain, of: adopt))
        #expect(plain?["endsTerminal"] == nil)
    }

    // A refused take over reads in the person's language, by acpmux's reason and never by its English message.
    @Test func aRefusedTakeOverIsWordedByItsReason() {
        #expect(TerminalChatHandler.refusal("terminal.still_runs") == MiscHandlerStrings.terminalChatAgentStillRuns)
        #expect(TerminalChatHandler.refusal("terminal.not_agent") == MiscHandlerStrings.terminalChatNoAgentProcess)
        #expect(TerminalChatHandler.refusal("terminal.works_below") == MiscHandlerStrings.terminalChatWorksBelow)
        #expect(TerminalChatHandler.refusal("adopt.live") == MiscHandlerStrings.terminalChatRunsElsewhere)
        #expect(TerminalChatHandler.refusal(nil) == MiscHandlerStrings.terminalChatTakeOverFailed)
        #expect(TerminalChatHandler.refusal("something.new") == MiscHandlerStrings.terminalChatTakeOverFailed)
    }

    // A terminal whose agent ended by itself (reported done, the shell back in front) has no process to end, so the
    // switch names none; a suspended agent or a stale report still names its process. A chat that already runs its
    // conversation answers a take over with nothing to take, which is no failure.
    @Test func anAgentThatAlreadyEndedIsNotEndedAgainAndItsChatNeedsNoTakeOver() {
        #expect(TerminalProcessInfoRequest.agentEnded(.done, running: nil))
        #expect(!TerminalProcessInfoRequest.agentEnded(.done, running: "agy"))
        #expect(!TerminalProcessInfoRequest.agentEnded(.idle, running: nil))
        #expect(!TerminalProcessInfoRequest.agentEnded(nil, running: nil))
        #expect(TerminalChatHandler.failure(taken: true, reason: nil) == nil)
        #expect(TerminalChatHandler.failure(taken: false, reason: "watch.not_watching") == nil)
        #expect(TerminalChatHandler.failure(taken: false, reason: "terminal.still_runs") == MiscHandlerStrings.terminalChatAgentStillRuns)
        #expect(TerminalChatHandler.failure(taken: false, reason: nil) == MiscHandlerStrings.terminalChatTakeOverFailed)
    }

    // A chat's lane says when a terminal holds its conversation (acpmux's `held: terminal` tag on a chat that only
    // shows it): Switch to Terminal then shows that terminal. Without the tag, or once the chat runs the conversation
    // again, a terminal's stale report is not followed.
    @Test func aLaneSaysWhenATerminalHoldsItsConversation() {
        func lane(_ extra: [String: Any]) -> AgentActivityLane? {
            AgentActivityLane.of(summary: ["sessionId": "s-1", "lane": ["state": "idle"]].merging(extra) { $1 })
        }
        #expect(lane(["watching": "antigravity", "tags": ["held": "terminal"]])?.heldByTerminal == true)
        #expect(lane(["tags": ["held": "terminal"]])?.heldByTerminal == false)
        #expect(lane(["watching": "claude", "tags": ["via": "terminal"]])?.heldByTerminal == false)
        #expect(lane([:])?.heldByTerminal == false)
        // A chat that watches does not run its conversation: after a hand-off its terminal does, held there or
        // followed there (Claude Code, Codex: writable with `via: terminal`, View Only without, as the setting says).
        // The chat's tab gives its place to the terminal in each, and Switch to Chat brings that chat back.
        #expect(lane(["watching": "antigravity", "tags": ["held": "terminal"]])?.watches == true)
        #expect(lane(["watching": "claude", "tags": ["via": "terminal"]])?.watches == true)
        #expect(lane(["watching": "claude"])?.watches == true)
        #expect(lane(["tags": ["via": "terminal"]])?.watches == false)
        #expect(lane([:])?.watches == false)
    }

    // The route's facts of a terminal: the turn its agent runs (a switch that takes over would cut it), and whether
    // this Mac's acpmux can end that agent. A tab no local daemon holds is not this Mac's to end.
    @Test func aTerminalsFactsNameItsRunningTurnAndWhetherItsAgentCanBeEnded() {
        let services = TerminalChatTests.services()
        let tab = TabModel(TabSnapshot(surface: SurfaceID(rawValue: 1)))
        tab.agent = AgentStatus(surface: SurfaceID(rawValue: 1), state: .idle, session: "c-1", agent: "antigravity")
        #expect(!TerminalChatHandler.facts(tab, services: services).facts.busy)
        #expect(!TerminalChatHandler.facts(tab, services: services).facts.handsOver)
        #expect(!TerminalChatHandler.endsAgent(of: tab, services: services))
        tab.agent = AgentStatus(surface: SurfaceID(rawValue: 1), state: .working, session: "c-1", agent: "antigravity")
        #expect(TerminalChatHandler.facts(tab, services: services).facts.busy)
    }

    // The hand-off's terminal names its conversation while its agent's report names none: no report yet, or the
    // daemon's screen report, which names the agent's program (`agy`) and its process (`pid:<n>`) and replaces the
    // hand-off's own report once the agent draws a turn (Antigravity 1.5.23). Switch to Chat refused there with
    // "runs no agent session". A report that names a session wins.
    @Test func theHandOffsTerminalNamesItsConversationWhileItsAgentReportsOnlyItsProcess() {
        let services = TerminalChatTests.services()
        let tab = TabModel(TabSnapshot(surface: SurfaceID(rawValue: 1)))
        // The terminal is the local Mac's: a hand-off's terminal is one tab of one machine.
        let chats = services.agentTabs.terminalChat, local = services.machines.local, listing = services.agentTabs.daemonListing
        services.agentTabs.daemonListing = { _ in local }
        let key = "antigravity:c-1", before = chats.holders[key]
        chats.holders[key] = TerminalChatTabs.Holder(tab: tab.id, machine: local.machineID)
        defer { chats.holders[key] = before; services.agentTabs.daemonListing = listing }
        func named() -> [String?] { let facts = TerminalChatHandler.facts(tab, services: services).facts; return [facts.agent, facts.session] }
        #expect(named() == ["antigravity", "c-1"])
        tab.agent = AgentStatus(surface: SurfaceID(rawValue: 1), state: .idle, session: nil, agent: "agy")
        #expect(named() == ["antigravity", "c-1"])
        tab.agent = AgentStatus(surface: SurfaceID(rawValue: 1), state: .idle, session: "pid:4242", agent: "agy")
        #expect(named() == ["antigravity", "c-1"])
        tab.agent = AgentStatus(surface: SurfaceID(rawValue: 1), state: .idle, session: "c-2", agent: "antigravity")
        #expect(named() == ["antigravity", "c-2"])
        // Another harness's agent in that terminal is not the conversation's.
        tab.agent = AgentStatus(surface: SurfaceID(rawValue: 1), state: .idle, session: nil, agent: "claude")
        #expect(named() == ["claude", nil])
    }

    // The conversation has one tab that changes its content: a terminal that takes its chat's cell reads as that chat
    // until its look is dropped (its agent named the tab, or the hand-off failed), on its own machine only. Shown
    // before, the tab read as a new shell for a second (user 2026-12-03: "a quick tab that opens as a terminal").
    @Test func aTerminalInItsChatsPlaceReadsAsThatChatUntilItsLookIsDropped() {
        let chats = TerminalChatTests.services().agentTabs.terminalChat
        let tab = TabModel(TabSnapshot(surface: SurfaceID(rawValue: 7)))
        let face = TerminalChatTabs.Face(title: "Fix the build", icon: .terminalAgentMark("antigravity"), machine: "mac-1")
        #expect(chats.face(of: tab, machine: "mac-1") == nil)
        chats.keep(nil, on: tab.surface)
        #expect(!chats.keepsFace(tab.surface))
        chats.keep(face, on: tab.surface)
        #expect(chats.face(of: tab, machine: "mac-1") == face)
        #expect(chats.face(of: tab, machine: "mac-2") == nil)
        #expect(chats.face(of: tab, machine: nil) == nil)
        #expect(chats.face(of: TabModel(TabSnapshot(surface: SurfaceID(rawValue: 8))), machine: "mac-1") == nil)
        chats.dropFace(tab.surface)
        #expect(chats.face(of: tab, machine: "mac-1") == nil)
        #expect(!chats.keepsFace(tab.surface))
        // While its agent runs the conversation the tab keeps the chat's name, the one the chat has now: Claude Code
        // called its session `claude-1-jolly-pony` and the tab changed its name a second after the switch.
        let lane = { (title: String) in AgentActivityLane(id: "run-1", name: "mac/chat", title: title, peer: nil, parent: nil, state: .idle, since: nil, error: nil) }
        #expect(TerminalChatTabs.title(of: face, lane: nil) == "Fix the build")
        #expect(TerminalChatTabs.title(of: face, lane: lane("Build fixed")) == "Build fixed")
        #expect(TerminalChatTabs.title(of: face, lane: lane("mac/chat")) == "Fix the build") // an untitled chat's lane: its run's name
        #expect(TerminalChatTabs.title(of: face, lane: lane("")) == "Fix the build")
    }

    // A name the person gave the terminal's tab wins over the look it keeps, as on every tab: the kept look showed the
    // chat's title over it.
    @Test func aNameThePersonGaveTheTerminalWinsOverItsKeptLook() {
        let face = TerminalChatTabs.Face(title: "Fix the build", icon: .terminalAgentMark("claude"), machine: "mac-1", run: "run-1")
        let lane = AgentActivityLane(id: "run-1", name: "mac/chat", title: "Build fixed", peer: nil, parent: nil, state: .idle, since: nil, error: nil)
        #expect(TerminalChatTabs.title(of: face, lane: lane, named: "my agent") == "my agent")
        #expect(TerminalChatTabs.title(of: face, lane: lane, named: "") == "Build fixed")
        #expect(TerminalChatTabs.title(of: face, lane: lane, named: nil) == "Build fixed")
    }

    // One take over of a conversation runs at a time: a second Switch to Chat before the first had its answer opened a
    // second tab on the chat's run. Another conversation's is its own, and the next one starts when the first ended.
    @Test func aSecondTakeOverOfAConversationWaitsForTheFirstToEnd() {
        let chats = TerminalChatTests.services().agentTabs.terminalChat
        #expect(chats.begins("claude:s-1"))
        #expect(!chats.begins("claude:s-1"))
        #expect(chats.begins("claude:s-2"))
        chats.ends("claude:s-1")
        #expect(chats.begins("claude:s-1"))
    }

    // The chat's tab comes as soon as its run has the conversation, before acpmux's answer. An answer lost after that
    // (the line's deadline) is no refusal: the terminal's look was put back and the switch said it failed.
    @Test func aTakeOverWhoseTabAlreadyCameIsTakenAlsoWithoutItsAnswer() {
        let taken = { (answered: Bool, shown: Bool) in TerminalChatRules.taken(answered: answered, shown: shown, reason: nil, wasHeld: true, over: false, follows: false) }
        #expect(taken(true, false) == .inPlace)
        #expect(taken(false, true) == .inPlace)
        #expect(taken(false, false) == .refused)
    }

    // A chat that already runs its conversation takes nothing (its terminal's agent ended by itself first). The
    // terminal a hand-off opened goes only when it runs no program: with an editor or a second agent in front, the
    // chat's tab took its cell and the program ended with the tab, with no question. Now the chat shows beside it.
    // The same where acpmux looks at the program in front and finds no agent (one process runs a conversation).
    @Test func aChatThatRunsItsConversationNeverClosesATerminalThatRunsAProgram() {
        let after = { (reason: String?, wasHeld: Bool, over: Bool) in
            TerminalChatRules.taken(answered: false, shown: false, reason: reason, wasHeld: wasHeld, over: over, follows: false)
        }
        #expect(after("watch.not_watching", false, true) == .inPlace) // back at its shell: the chat takes its place
        #expect(after("watch.not_watching", false, false) == .beside)
        #expect(after("terminal.not_agent", false, false) == .beside)
        #expect(after("terminal.not_agent", true, false) == .refused) // a held chat's terminal: nothing was taken
        #expect(after("terminal.still_runs", false, false) == .refused)
        // A process the terminal's agent started: the person is asked, and a chat that can follow it ends nothing.
        #expect(after("terminal.works_below", true, false) == .asks)
        #expect(TerminalChatRules.taken(answered: false, shown: false, reason: "terminal.works_below", wasHeld: true, over: false, follows: true) == .beside)
    }

    // Switch to Terminal closes the chat's tab only for a chat that does not run its conversation: one a terminal
    // holds, or one that follows the terminal its own hand-off opened (and then only once that terminal's daemon
    // says that a program runs there, the handler's read). A terminal restored after a relaunch keeps the report
    // of the session at its bare shell, and the chat that ran the conversation lost its tab to it.
    @Test func switchToTerminalKeepsTheTabOfAChatThatRunsItsConversation() {
        #expect(TerminalChatRules.closesChat(held: true, watches: false, shows: "made", holder: nil))
        #expect(TerminalChatRules.closesChat(held: false, watches: true, shows: "made", holder: "made"))
        #expect(!TerminalChatRules.closesChat(held: false, watches: false, shows: "made", holder: "made")) // the restored shell
        #expect(!TerminalChatRules.closesChat(held: false, watches: true, shows: "other", holder: "made")) // a pair's chat
        #expect(!TerminalChatRules.closesChat(held: false, watches: true, shows: nil, holder: nil))
    }

    // A hand-off's terminal is one tab of one machine: a forked workspace keeps its tab ids on another machine, and
    // a same-id tab there named the conversation too (its Switch to Chat row, and the resume line typed into it).
    @Test func aHandOffsTerminalIsItsTabOnItsOwnMachineOnly() {
        let chats = TerminalChatTabs(defaults: UserDefaults(testSuiteName: "terminal-chat-machine-\(UUID().uuidString)")!)
        chats.holders["codex:s-1"] = TerminalChatTabs.Holder(tab: "tab-1", machine: "mac-1")
        #expect(chats.conversation(heldBy: "tab-1", machine: "mac-1").map { [$0.harness, $0.session] } == ["codex", "s-1"])
        #expect(chats.conversation(heldBy: "tab-1", machine: "mac-2") == nil)
        #expect(chats.conversation(heldBy: "tab-1", machine: nil) == nil)
        #expect(chats.conversation(heldBy: "tab-2", machine: "mac-1") == nil)
    }

    // A hand-off that failed after its terminal was made leaves no look behind: the new shell read as the chat.
    @Test func aFailedHandOffLeavesNoTerminalThatReadsAsItsChat() {
        let chats = TerminalChatTabs(defaults: UserDefaults(testSuiteName: "terminal-chat-failed-\(UUID().uuidString)")!)
        let made = SurfaceID(rawValue: 31), other = SurfaceID(rawValue: 32)
        chats.keep(TerminalChatTabs.Face(title: "Fix the build", icon: .terminalAgentMark("claude"), machine: "mac-1", run: "run-1"), on: made)
        chats.keep(TerminalChatTabs.Face(title: "Other", icon: .terminalAgentMark("codex"), machine: "mac-1", run: "run-2"), on: other)
        chats.dropFaces(of: "run-1")
        #expect(!chats.keepsFace(made))
        #expect(chats.keepsFace(other))
    }

    // The record of the terminals hand-offs opened is bounded, and the bound never drops the entry a hand-off just
    // set: it dropped by key order, so a conversation whose key sorts first lost its terminal at once (its Switch to
    // Chat then opened a second tab beside the terminal).
    @Test func theBoundOnHandOffTerminalsNeverDropsTheOneJustSet() {
        let chats = TerminalChatTabs(defaults: UserDefaults(testSuiteName: "terminal-chat-holders-\(UUID().uuidString)")!)
        let holder = { (tab: String) in TerminalChatTabs.Holder(tab: tab, machine: "mac-1") }
        for index in 0..<TerminalChatTabs.holdersKept { chats.holders[String(format: "codex:%03d", index)] = holder("tab-\(index)") }
        chats.holders["antigravity:first"] = holder("tab-new")
        #expect(chats.holders.count == TerminalChatTabs.holdersKept)
        #expect(chats.holders["antigravity:first"] == holder("tab-new"))
        #expect(chats.holders["codex:000"] == nil && chats.holders["codex:001"] == holder("tab-1"))
    }

    // A terminal whose chat takes the conversation back keeps the look it had until its tab closes. The hand-off's own
    // wait drops only the look that reads as its chat (`run`), and nothing of the cell changes meanwhile, also not its
    // unread mark (the agent's end marks a terminal). Shown before: the tab read as its folder, with the terminal icon
    // and a blue dot, for about 215 ms before the chat's tab took its cell. A refused take over puts back what was there.
    @Test func aTerminalItsChatTakesOverKeepsItsLookUntilItsTabCloses() {
        let chats = TerminalChatTests.services().agentTabs.terminalChat
        let tab = TabModel(TabSnapshot(surface: SurfaceID(rawValue: 21)))
        let reads = TerminalChatTabs.Face(title: "Fix the build", icon: .terminalAgentMark("claude"), machine: "mac-1", run: "run-1")
        chats.keep(reads, on: tab.surface)
        #expect(!chats.freezes(tab, machine: "mac-1")) // it reads as its chat: its own marks show
        let kept = TerminalChatTabs.Face(title: "Fix the build", icon: .terminalAgentMark("claude"), machine: "mac-1")
        let before = chats.look(on: tab.surface)
        chats.keep(kept, on: tab.surface)
        #expect(chats.freezes(tab, machine: "mac-1"))
        #expect(!chats.freezes(tab, machine: "mac-2"))
        chats.dropFace(tab.surface, of: "run-1") // the hand-off's wait, when the terminal's agent is over
        #expect(chats.face(of: tab, machine: "mac-1") == kept)
        chats.put(back: before, on: tab.surface)
        #expect(chats.face(of: tab, machine: "mac-1") == reads)
        chats.dropFace(tab.surface, of: "run-2")
        #expect(chats.keepsFace(tab.surface))
        chats.dropFace(tab.surface, of: "run-1")
        #expect(!chats.keepsFace(tab.surface))
        chats.keep(kept, on: tab.surface)
        chats.put(back: nil, on: tab.surface)
        #expect(!chats.keepsFace(tab.surface))
    }

    // The terminal that runs a chat's conversation reads as that chat, with the terminal agent's mark: at the switch,
    // and from the frame the chat's tab goes when a turn kept the two side by side (the tab read as
    // `claude-1-sequential-parrot` then). A harness with no brand keeps the chat's own icon.
    @Test func theTerminalsLookIsItsChatsTitleWithTheTerminalAgentsMark() {
        let shown = CmuxNextTabs.TabItem(id: CmuxNextTabs.TabID("tab_1"), title: "Fix the build", icon: .agentMark("claude"))
        let look = TerminalChatTabs.terminalFace(shown, harness: "claude", machine: "mac-1", run: "run-1")
        #expect(look == TerminalChatTabs.Face(title: "Fix the build", icon: .terminalAgentMark("claude"), machine: "mac-1", run: "run-1"))
        #expect(TerminalChatTabs.terminalFace(shown, harness: "no-such-harness", machine: "mac-1", run: "run-1").icon == .agentMark("claude"))
        #expect(TerminalChatTabs.terminalFace(shown, harness: nil, machine: "mac-1", run: "run-1").icon == .agentMark("claude"))
    }

    // The terminal's agent ends before the chat's tab takes its cell, which marks a terminal finished and unread: the
    // finished dot showed at the end of the title for the frames between (measured on a 64 fps film).
    @Test func aTerminalItsChatTakesOverShowsNoMarkOfItsAgentsEnd() {
        var ended = CmuxNextTabs.TabItem(id: CmuxNextTabs.TabID("tab_1"), title: "Fix the build", icon: .terminalAgentMark("claude"), isUnread: true, status: .success)
        ended.statusDetail = "Finished"
        let shown = TerminalChatTabs.unmarked(ended)
        #expect(shown.status == .none && !shown.isUnread && shown.statusDetail == nil && shown.blockedKind == nil)
        #expect((shown.title, shown.icon) == (ended.title, ended.icon))
    }

    // A run the person already confirmed is not asked again, whatever it would lose: the sheet's own re-run.
    @Test func aConfirmedRunIsNotAskedAgain() throws {
        let services = TerminalChatTests.services()
        let tab = TabModel(TabSnapshot(surface: SurfaceID(rawValue: 1)))
        let confirmed = ActionInvocation().confirmed()
        #expect(try !TerminalChatHandler.asks(confirmed, about: .cutsTurn, on: tab, services: services))
        #expect(try !TerminalChatHandler.asks(confirmed, about: .stopsWork, on: tab, services: services))
    }

    /// A terminal restored after a restart keeps the report of a session its agent no longer runs. The chat's toggle
    /// showed that shell, and asked it for the conversation, while the hand-off's terminal ran it. The terminal the
    /// hand-off opened comes first; one that is closed changes nothing.
    @Test func theHandOffsTerminalShowsBeforeOneThatOnlyKeepsTheSessionsReport() {
        #expect(TerminalChatRules.holderFirst(["restored", "made"], holder: "made") == ["made", "restored"])
        #expect(TerminalChatRules.holderFirst(["made", "restored"], holder: "made") == ["made", "restored"])
        #expect(TerminalChatRules.holderFirst(["restored", "other"], holder: "closed") == ["restored", "other"])
        #expect(TerminalChatRules.holderFirst(["restored"], holder: nil) == ["restored"])
    }

    /// Switch to Terminal runs again in the terminal the last hand-off opened, only when that terminal is back at its
    /// shell: the resume line is never typed into a program, and never when the daemon does not say what runs there.
    @Test func theResumeLineIsTypedOnlyIntoATerminalAtItsShell() {
        typealias Info = TerminalProcessInfoRequest.Response
        #expect(TerminalProcessInfoRequest.atShell(Info(pid: 7, foregroundExecutable: "/bin/zsh", foregroundPid: 7)))
        #expect(!TerminalProcessInfoRequest.atShell(Info(pid: 7, foregroundExecutable: "/usr/local/bin/agy", foregroundPid: 9)))
        #expect(!TerminalProcessInfoRequest.atShell(Info(pid: 7, foregroundExecutable: "/usr/bin/vim", foregroundPid: 9)))
        #expect(!TerminalProcessInfoRequest.atShell(Info(pid: 7)))
        #expect(!TerminalProcessInfoRequest.atShell(nil))
        // A terminal restored after a relaunch still reports its agent as idle, with only its shell in front: there is
        // no agent to end (acpmux refused the shell as `terminal.not_agent`, and Switch to Chat was a dead end).
        #expect(TerminalProcessInfoRequest.runsNoAgent(Info(pid: 7, foregroundExecutable: "/bin/zsh", foregroundPid: 7), reported: .idle, reports: true))
        #expect(!TerminalProcessInfoRequest.runsNoAgent(Info(pid: 7, foregroundExecutable: "/usr/local/bin/codex", foregroundPid: 9), reported: .idle, reports: true))
        #expect(TerminalProcessInfoRequest.runsNoAgent(Info(pid: 7), reported: nil, reports: false))
        #expect(!TerminalProcessInfoRequest.runsNoAgent(nil, reported: .idle, reports: true))
    }

    /// A hand-off lasts while its terminal runs `acpmux resume-here` (it waits for the chat's turn). With the chat not
    /// held, anything else in front says that it is over: the shell (the agent quit, or the resume was refused) and any
    /// other program the person started there since. The app's acpmux is a link to its `cmux` binary, and the daemon
    /// reports the resolved path. No answer keeps the hand-off.
    @Test func aHandOffIsOverWhenItsTerminalNoLongerRunsTheResume() throws {
        typealias Info = TerminalProcessInfoRequest.Response
        let bin = FileManager.default.temporaryDirectory.appendingPathComponent("hand-off-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bin) }
        let cmux = bin.appendingPathComponent("cmux"), acpmux = bin.appendingPathComponent("acpmux")
        try Data().write(to: cmux)
        try FileManager.default.createSymbolicLink(at: acpmux, withDestinationURL: cmux)
        let ended = { (program: String?) in TerminalProcessInfoRequest.handOffEnded(program.map { Info(pid: 7, foregroundExecutable: $0, foregroundPid: 9) }, acpmux: acpmux) }
        #expect(!ended(cmux.resolvingSymlinksInPath().path))
        #expect(!ended(acpmux.path))
        #expect(ended("/bin/zsh"))
        #expect(ended("/usr/local/bin/agy"))
        #expect(ended("/usr/bin/vim"))
        #expect(!ended(nil))
        #expect(!TerminalProcessInfoRequest.handOffEnded(Info(pid: 7), acpmux: acpmux))
    }

    /// A shell that still reads its start files has finished no command, however long it takes: the resume line waits
    /// typed, and its hand-off is not over (a second one opened a second terminal, whose resume was refused). Only a
    /// command that finished since the line was typed says that the line ran to its end.
    @Test func aHandOffsLineHasEndedOnlyOnceItsShellFinishedACommandSinceItWasTyped() {
        let refused = TerminalCommandResult(exitCode: 2, duration: .milliseconds(40)), earlier = TerminalCommandResult(exitCode: 0, duration: .seconds(3))
        #expect(!TerminalChatRules.lineEnded(last: nil as TerminalCommandResult?, before: nil))
        #expect(TerminalChatRules.lineEnded(last: refused, before: nil))
        #expect(!TerminalChatRules.lineEnded(last: earlier, before: earlier))
        #expect(TerminalChatRules.lineEnded(last: refused, before: earlier))
    }

    /// Background work the person agreed to stop is waited for by nothing, so the terminal takes the chat's cell at
    /// once, as for an idle chat (beside the chat it showed as a second tab for a second). Such a chat reads as
    /// working with no turn open. An open turn is always waited for, and so is background work nobody agreed to stop
    /// (a scripted run without `confirm`).
    @Test func aHandOffWaitsForATurnOrForBackgroundWorkThePersonDidNotAgreeToStop() {
        #expect(!TerminalChatRules.waits(busy: false, backgroundWork: false, stops: false, turn: false))
        #expect(TerminalChatRules.waits(busy: true, backgroundWork: true, stops: false, turn: false))
        #expect(!TerminalChatRules.waits(busy: true, backgroundWork: true, stops: true, turn: false))
        #expect(TerminalChatRules.waits(busy: true, backgroundWork: true, stops: true, turn: true))
        #expect(TerminalChatRules.waits(busy: true, backgroundWork: false, stops: false, turn: true))
    }

    /// Switch to Chat on a terminal asks for the conversation, also where the person started the agent: the chat takes
    /// the terminal's place (user 2026-12-04). Before, a Claude Code or Codex terminal the person opened kept running
    /// the agent and its chat opened beside it as a View Only watch. A chat's own facts ask nothing.
    @Test func switchToChatOnATerminalThePersonOpenedTakesItsPlace() {
        let services = TerminalChatTests.services()
        let terminal = TabModel(TabSnapshot(surface: SurfaceID(rawValue: 1)))
        terminal.agent = AgentStatus(surface: SurfaceID(rawValue: 1), state: .idle, session: "c-1", agent: "claude")
        var read = TerminalChatHandler.switchFacts(terminal, services: services).facts
        #expect(read.asksBack)
        #expect(!read.ownTerminal, "no hand-off opened it")
        // Open Terminal as Chat (the CLI's, MCP's) asks nothing: it leaves the terminal and its agent running.
        var opens = TerminalChatHandler.switchFacts(terminal, services: services, asksBack: false).facts
        #expect(!opens.asksBack)
        opens.handsOver = true
        #expect(WindowRules().terminalChatToggle(opens) == .toChat(harness: "claude", session: "c-1", takesOver: false, cutsTurn: false))
        // On this Mac (its acpmux can end the agent): Rust's route takes over, and asks first only for a running turn.
        read.handsOver = true
        #expect(WindowRules().terminalChatToggle(read) == .toChat(harness: "claude", session: "c-1", takesOver: true, cutsTurn: false))
        read.busy = true
        #expect(WindowRules().terminalChatToggle(read) == .toChat(harness: "claude", session: "c-1", takesOver: true, cutsTurn: true))
        // Another machine's terminal: nothing here can end its agent, so its chat still follows it beside it.
        read.handsOver = false; read.busy = false
        #expect(WindowRules().terminalChatToggle(read) == .toChat(harness: "claude", session: "c-1", takesOver: false, cutsTurn: false))
    }

    /// The terminal the person started the agent in closes at Switch to Chat only once that agent is over: its report
    /// is done or gone, or its shell went. A refused adopt leaves it running the conversation.
    @Test func thePersonsTerminalClosesOnlyOnceItsAgentIsOver() {
        #expect(!TerminalChatRules.agentOver(dead: false, reports: true, done: false))
        #expect(TerminalChatRules.agentOver(dead: false, reports: true, done: true))
        #expect(TerminalChatRules.agentOver(dead: false, reports: false, done: false))
        #expect(TerminalChatRules.agentOver(dead: true, reports: true, done: false))
    }

    /// A chat with a background subagent and no turn open: acpmux's `status` is `ready` while its lane works.
    @Test func aLaneWithBackgroundWorkAloneHasNoTurnOpen() throws {
        let row: (String) -> [String: Any] = { ["sessionId": "s1", "status": $0, "workingBelow": true, "lane": ["state": "working"]] }
        #expect(try #require(AgentActivityLane.of(summary: row("ready"))).inTurn == false)
        #expect(try #require(AgentActivityLane.of(summary: row("running"))).inTurn)
        #expect(try #require(AgentActivityLane.of(summary: row("waiting"))).inTurn)
    }
}
