@testable import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextHibernation
@testable import CmuxNextHomeEngine
import Foundation
import Testing

/// An idle vim or htop: the daemon reports its command `in_use` (it took the terminal for interaction) and no `busy`,
/// so `commandSinceMs` is nil. It is still a command the person runs: whatever keeps or frees a terminal counts it as
/// a running command (auto-archive, workspace activity for hibernation, terminal parking and the dock's unused shell),
/// as it counts a quiet `sleep 600`. Before, each read only `commandSinceMs`, so an idle vim with unsaved edits looked
/// like a shell nobody used. An agent TUI typed at the shell is `in_use` too, but its own state decides.
@MainActor @Suite
struct InteractiveCommandCountsAsRunningTests {
    /// One workspace of one pane with one terminal tab, on a daemon that can park terminals.
    private static func store() throws -> (DaemonStore, WorkspaceModel, TabModel) {
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 1), title: "vim")])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(pane.id), panes: [pane])
        let workspace = WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: "in-use-ws"),
                                          name: "in use", screens: [screen])
        let store = DaemonStore()
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1","capabilities":["tab-park-v1","tab-restart-kept-layout-v1"]}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: DaemonTree(registryID: "s-local", workspaces: [workspace]))
        let model = try #require(store.workspaces.first)
        let tab = try #require(model.screens.first?.panes.first?.tabs.first)
        try #require(tab.kind == .pty, "fixture: the tab is a terminal")
        return (store, model, tab)
    }

    /// What each reader says about the tab's workspace or the tab.
    private struct Reads: Equatable {
        var since: UInt64?
        var activity, archive, dock: Bool
        var parkCommandSince: Date?, parkPromptSince: Date?
        var parkInteractive = false
    }

    private static func reads(_ store: DaemonStore, _ workspace: WorkspaceModel, _ tab: TabModel) throws -> Reads {
        let park = DaemonParkableTerminals(store: store, connection: { nil })
        try #require(park.canPark, "fixture: the daemon parks terminals")
        let terminal = try #require(park.terminals(in: [workspace.id]).first)
        return Reads(
            since: tab.runningCommandSinceMs,
            activity: WorkspaceActivityFacts(workspace, tabs: [tab]).running,
            archive: AutoArchiveCandidates(stores: [store]).candidate(workspace, item: "item").running,
            dock: DockWorkspace.DockTab(tab).commandRunning,
            parkCommandSince: terminal.commandSince, parkPromptSince: terminal.promptSince,
            parkInteractive: terminal.interactive)
    }

    @Test func anIdleVimIsARunningCommandForEveryReaderThatKeepsATerminal() throws {
        let (store, workspace, tab) = try Self.store()
        tab.applyState(nil, progress: nil, promptSinceMs: 1_000)
        let atPrompt = try Self.reads(store, workspace, tab)
        #expect(atPrompt == Reads(since: nil, activity: false, archive: false, dock: false,
                                  parkCommandSince: nil, parkPromptSince: Date(timeIntervalSince1970: 1)),
                "fixture: a shell at its prompt runs nothing")

        // vim starts: `in_use`, no `busy`, no prompt.
        tab.applyState(nil, progress: nil, inUseSinceMs: 2_000)
        #expect(tab.commandSinceMs == nil, "an interactive command must not be work in progress (no spinner)")
        let vim = try Self.reads(store, workspace, tab)
        #expect(vim.since == 2_000)
        #expect(vim.activity, "workspace activity (hibernation) did not count the idle vim as a running command")
        #expect(vim.archive, "auto-archive did not count the idle vim as a running command")
        #expect(vim.dock, "the dock took the tab with vim in it for an unused shell")
        #expect(vim.parkCommandSince == Date(timeIntervalSince1970: 2), "parking did not see the command that runs")
        #expect(vim.parkPromptSince == nil)
        #expect(vim.parkInteractive, "parking would relaunch the vim and lose its buffer")

        // An idle agent TUI typed at the shell is `in_use` too, but its own state decides: it may hibernate and resume.
        // It reports from inside its command, so after the command started (2_000).
        tab.agent = AgentStatus(surface: 1, state: .idle, source: "hook", session: "s1", agent: "claude", updatedAtMs: 2_500)
        let agent = try Self.reads(store, workspace, tab)
        #expect(agent.since == nil && !agent.activity && !agent.archive && !agent.parkInteractive,
                "an idle agent counted as a running command: \(agent)")
        #expect(tab.runsCommandOrAgent, "closing the tab unasked would lose the agent")

        // The agent exits without its end hook (its idle row stays), then vim starts after the agent's last report:
        // the row is not the program, so the vim counts everywhere and freeing keeps it (the daemon's
        // command_is_agent).
        tab.applyState(nil, progress: nil, inUseSinceMs: 4_000)
        let staleRow = try Self.reads(store, workspace, tab)
        #expect(staleRow.since == 4_000 && staleRow.activity && staleRow.archive && staleRow.parkInteractive,
                "a vim after an agent whose end hook was lost did not count as a running command: \(staleRow)")
        let stalePark = DaemonParkableTerminals(store: store, connection: { nil })
        let staleFreeing = try #require(LocalTerminalFreeing(stalePark).terminals(in: [workspace.id]).first)
        #expect(staleFreeing.agent == nil, "freeing took the stale agent row for the vim: \(String(describing: staleFreeing.agent))")
        // A quiet command after the stale row (`sleep 600`) is not the agent either.
        tab.applyState(nil, progress: nil, commandSinceMs: 4_000)
        #expect(!tab.runsLiveAgent && tab.runningCommandSinceMs == 4_000, "a quiet command after a stale agent row read as the agent")
        // A report at the command's own start time is the agent's (the daemon's `>=`).
        tab.applyState(nil, progress: nil, inUseSinceMs: 2_500)
        #expect(tab.runsLiveAgent, "an agent that reported at its command's start was not the command")
        tab.agent = nil
        #expect(tab.runsCommandOrAgent && workspace.runsCommandOrAgent)
        tab.applyState(nil, progress: nil)
        #expect(!tab.runsCommandOrAgent && !workspace.runsCommandOrAgent, "a shell at its prompt has nothing to lose")
        tab.applyState(nil, progress: nil, inUseSinceMs: 2_000)

        // claude, /exit, then vim: the ended agent is not the program any more, so the vim counts everywhere, and
        // freeing keeps it (resuming the agent there would replace the vim and lose its buffer).
        tab.agent = AgentStatus(surface: 1, state: .done, source: "hook", session: "s1", agent: "claude")
        let afterAgent = try Self.reads(store, workspace, tab)
        #expect(afterAgent.since == 2_000 && afterAgent.activity && afterAgent.archive && afterAgent.parkInteractive,
                "a vim after an ended agent did not count as a running command: \(afterAgent)")
        let park = DaemonParkableTerminals(store: store, connection: { nil })
        var freeing = try #require(LocalTerminalFreeing(park).terminals(in: [workspace.id]).first)
        #expect(freeing.agent == nil, "freeing took the ended agent for the program: \(String(describing: freeing.agent))")
        freeing.workspaceLastActive = Date(timeIntervalSince1970: 0)
        let relaunch = WorkspaceFreeingPlanner.Policy(enabled: true, idleMinutes: 1, agents: true, runningCommands: .relaunch)
        #expect(WorkspaceFreeingPlanner().plan([freeing], policy: relaunch, now: Date(timeIntervalSince1970: 100_000)).due.isEmpty,
                "freeing parked the vim after an ended agent")
        tab.agent = nil

        // A quiet command reads the same, as before.
        tab.applyState(nil, progress: nil, commandSinceMs: 3_000)
        let quiet = try Self.reads(store, workspace, tab)
        #expect(quiet == Reads(since: 3_000, activity: true, archive: true, dock: true,
                               parkCommandSince: Date(timeIntervalSince1970: 3), parkPromptSince: nil, parkInteractive: false))
    }
}
