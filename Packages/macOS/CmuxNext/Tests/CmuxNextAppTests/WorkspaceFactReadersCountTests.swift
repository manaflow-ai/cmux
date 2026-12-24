import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextCompat
@testable import CmuxNextDaemon
@testable import CmuxNextKeepAwake
import Foundation
import Testing

/// Two services that live as long as the app keep one fact per workspace (`ObservedItemsFeed`): keep-awake (each
/// workspace's agent work and running commands) and the terminal clipboard reads (each workspace's terminals). Each
/// read every workspace's fact again when one changed: keep-awake a `flatMap` and a `contains` over the feed's items,
/// the clipboard reads a join of every workspace's terminals that the broker then put in a set and sorted. In a
/// session of 1,451 workspaces one tab's change cost a pass over all of them.
///
/// The count (``ObservationWork``, no clock): the workspaces and terminals each service looks at after ONE tab's
/// change, in a session of 200 workspaces and in one of 2,000. The two counts must be the same small number. Each
/// test also prints what the old read looked at in that session (the feed's items, counted as the old code read them).
@MainActor @Suite(.serialized)
struct WorkspaceFactReadersCountTests {
    private static func terminal(_ workspace: Int, _ index: Int) -> String { String(format: "term_%05ld_%ld", workspace, index) }

    /// `workspaces` workspaces, each one pane of three terminals. The first two have a terminal id (`term_…`); the
    /// third has none yet (a terminal the daemon has not named).
    private static func store(workspaces: Int) throws -> DaemonStore {
        let snapshots = (1...workspaces).map { workspace in
            let first = UInt64((workspace - 1) * 3)
            let tabs = (1...3).map { TabSnapshot(surface: SurfaceID(rawValue: first + UInt64($0)), title: "zsh") }
            let pane = PaneSnapshot(id: PaneID(rawValue: UInt64(workspace)), tabs: tabs)
            let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(workspace)), layout: .leaf(pane.id), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(workspace)), key: WorkspaceKey(rawValue: "facts-ws-\(workspace)"),
                                     name: "workspace \(workspace)", screens: [screen])
        }
        let store = DaemonStore()
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: DaemonTree(registryID: "s-local", workspaces: snapshots))
        try #require(store.workspaces.count == workspaces, "fixture: the store has \(store.workspaces.count) of \(workspaces) workspaces")
        for (index, workspace) in store.workspaces.enumerated() {
            let tabs = workspace.screens.flatMap(\.panes).flatMap(\.tabs)
            try #require(tabs.count == 3, "fixture: workspace \(index + 1) has \(tabs.count) tabs")
            tabs[0].terminalResourceID = ResourceID(rawValue: terminal(index + 1, 0))
            tabs[1].terminalResourceID = ResourceID(rawValue: terminal(index + 1, 1))
        }
        return store
    }

    /// Runs the main actor's queue until `fact` holds: yields, no wait for time to pass (the limit only ends a red run).
    private static func until(_ fact: () -> Bool) async -> Bool {
        let clock = ContinuousClock(), limit = clock.now.advanced(by: .seconds(60))
        while !fact() {
            guard clock.now < limit else { return false }
            await Task.yield()
        }
        return true
    }

    /// The broker's terminals after each subscribe it sent.
    private final class Subscriptions {
        var sent: [[String]] = []
    }

    /// A terminal that gets its id hands the broker its own workspace's terminals (2 before, 3 now), never the session's.
    @Test(.timeLimit(.minutes(3)), arguments: [200, 2_000])
    func aNewTerminalHandsTheClipboardBrokerItsWorkspaceOnly(workspaces: Int) async throws {
        let store = try Self.store(workspaces: workspaces)
        let subscriptions = Subscriptions()
        let broker = TerminalClipboardBroker(host: TerminalClipboardReadService.requestHost, environment: .init(
            setting: { .deny }, pasteboardText: { _ in nil }, ask: { _, _ in {} },
            subscribe: { terminals in subscriptions.sent.append(terminals) }, reply: { _, _ in }))
        broker.setConnection(1)
        let feed = broker.terminals(of: store)
        let work = ObservationWork()
        ObservationWork.$current.withValue(work) { feed.start() }
        defer { feed.stop() }
        let all = (1...workspaces).flatMap { [Self.terminal($0, 0), Self.terminal($0, 1)] }
        let first = Set(all.sorted().prefix(TerminalClipboardBroker.maxTerminals))
        try #require(await Self.until { broker.subscribedTerminals == first && broker.subscribing == nil },
                     "fixture: the broker never subscribed the session's first \(first.count) terminals")
        try #require(work.byStep["TerminalClipboardBroker.terminals"] == workspaces * 2,
                     "fixture: the first read handed the broker \(work.byStep), not each of the \(workspaces * 2) terminals once")

        // The change: the third terminal of a workspace in the middle gets its id, one that sorts first.
        let changed = store.workspaces[workspaces / 2]
        let before = feed.observedItems?.joined().count ?? 0
        work.reset()
        changed.screens[0].panes[0].tabs[2].terminalResourceID = ResourceID(rawValue: "term_00000_new")
        try #require(await Self.until { broker.subscribedTerminals.contains("term_00000_new") && broker.subscribing == nil },
                     "the broker never subscribed the new terminal")
        let steps = work.byStep
        print("clipboard reads, \(workspaces) workspaces, one new terminal: the broker was handed \(steps["TerminalClipboardBroker.terminals"] ?? 0) terminals (reading every workspace's again: \(before + 1)); workspaces mapped \(steps["ObservedItems.map"] ?? 0), listed \(steps["ObservedItems.list"] ?? 0)")
        #expect(steps["TerminalClipboardBroker.terminals"] == 5,
                "with \(workspaces) workspaces, one new terminal handed the broker \(steps["TerminalClipboardBroker.terminals"] ?? 0) terminals, not its workspace's 2 before and 3 now")
        #expect(steps["ObservedItems.map"] == 1, "one new terminal mapped \(steps["ObservedItems.map"] ?? 0) workspaces")
        #expect(steps["ObservedItems.list"] == nil, "one new terminal passed over the workspace list: \(steps)")
        // What it subscribes is what a sort of every terminal gives: the first of them, the new one included.
        let expected = (all + ["term_00000_new"]).sorted().prefix(TerminalClipboardBroker.maxTerminals)
        #expect(subscriptions.sent.last == Array(expected))

        // The id goes again: the subscription is the first read's.
        changed.screens[0].panes[0].tabs[2].terminalResourceID = nil
        try #require(await Self.until { broker.subscribedTerminals == first && broker.subscribing == nil },
                     "the broker kept a terminal that went")
        #expect(subscriptions.sent.last == all.sorted().prefix(TerminalClipboardBroker.maxTerminals).map { $0 })
    }

    /// A command that starts in one tab adjusts the keep-awake totals by its workspace, and the commands the rule
    /// is asked about are read from the workspaces that run one, never from every workspace.
    @Test(.timeLimit(.minutes(3)), arguments: [200, 2_000])
    func aCommandThatStartsAdjustsKeepAwakeByItsWorkspaceOnly(workspaces: Int) async throws {
        let store = try Self.store(workspaces: workspaces)
        let totals = KeepAwakeWorkTotals()
        let feed = KeepAwakeService.work(workspaces: { [weak store] in store?.workspaces }, commands: { true }, readWorkspace: { ws, readCmds in let tabs = ws.screens.flatMap(\.panes).flatMap(\.tabs); let cmds: [KeepAwakeCommandEntry] = readCmds ? tabs.compactMap { guard let since = $0.commandSinceMs else { return nil }; return KeepAwakeCommandEntry.from(KeepAwakeTabCommandSnapshot(commandSinceMs: since, commandSeenAt: $0.commandSeenAt, lastOutputMs: $0.lastOutputMs, lastOutputSeenAt: $0.lastOutputSeenAt, hasAgent: $0.agent != nil || $0.agentSession != nil, isTerminal: $0.kind == .pty)) } : []; return KeepAwakeWorkspaceWork(agentsWorking: StatusMapping.shared.isWorking(tabs: tabs), commands: cmds) }, totals: totals)
        let work = ObservationWork()
        ObservationWork.$current.withValue(work) { feed.start() }
        defer { feed.stop() }
        try #require(await Self.until { work.byStep["KeepAwakeWorkTotals.items"] == workspaces },
                     "fixture: the totals never got the first read of \(workspaces) workspaces: \(work.byStep)")
        #expect(totals.commands.commands.isEmpty)
        #expect(!totals.agentsWorking)

        let revision = totals.commandsRevision
        let before = feed.observedItems?.count ?? 0
        work.reset()
        store.workspaces[workspaces / 2].screens[0].panes[0].tabs[1].commandSinceMs = 1_000
        try #require(await Self.until { totals.commandsRevision != revision }, "the totals never heard of the command")
        // As the service does after the revision moved: the commands for the rule.
        let commands = ObservationWork.$current.withValue(work) { totals.commands }
        let steps = work.byStep
        let looked = (steps["KeepAwakeWorkTotals.item"] ?? 0) + (steps["KeepAwakeWorkTotals.items"] ?? 0) + (steps["KeepAwakeWorkTotals.commands"] ?? 0)
        print("keep-awake, \(workspaces) workspaces, one command starts: the service looked at \(looked) workspaces' facts (reading every workspace's again, for the commands and for the agents: \(before * 2)); workspaces mapped \(steps["ObservedItems.map"] ?? 0), listed \(steps["ObservedItems.list"] ?? 0)")
        #expect(commands.commands.count == 1)
        #expect(commands.commands.first?.sinceMs == 1_000)
        #expect(steps["KeepAwakeWorkTotals.item"] == 1, "one command adjusted the totals \(steps["KeepAwakeWorkTotals.item"] ?? 0) times")
        #expect(steps["KeepAwakeWorkTotals.items"] == nil, "one command passed over every workspace's facts: \(steps)")
        #expect(steps["KeepAwakeWorkTotals.commands"] == 1, "the commands were read from \(steps["KeepAwakeWorkTotals.commands"] ?? 0) workspaces, not the one that runs one")
        #expect(steps["ObservedItems.map"] == 1, "one command mapped \(steps["ObservedItems.map"] ?? 0) workspaces")
        #expect(steps["ObservedItems.list"] == nil, "one command passed over the workspace list: \(steps)")

        // The command ends: no command is left, by that workspace's change alone.
        work.reset()
        let ended = totals.commandsRevision
        store.workspaces[workspaces / 2].screens[0].panes[0].tabs[1].commandSinceMs = nil
        try #require(await Self.until { totals.commandsRevision != ended }, "the totals never heard the command end")
        #expect(totals.commands.commands.isEmpty)
        #expect(work.byStep["KeepAwakeWorkTotals.items"] == nil)

        // Mutating lastOutputMs on an idle tab (commandSinceMs == nil) must not re-map its workspace.
        work.reset()
        let idleRev = totals.commandsRevision
        store.workspaces[workspaces / 2].screens[0].panes[0].tabs[1].lastOutputMs = 2_000
        store.workspaces[0].screens[0].panes[0].tabs[0].commandSinceMs = 3_000
        try #require(await Self.until { totals.commandsRevision != idleRev }, "the totals never heard of the second command")
        #expect(work.byStep["ObservedItems.map"] == 1, "lastOutputMs on an idle tab re-mapped its workspace: \(work.byStep)")
    }

    /// The totals over workspaces' items: an agent at work in any workspace holds, until the last one stops; a pass
    /// over the items (a workspace came or went) starts from them again.
    @Test func theKeepAwakeTotalsFollowEachWorkspacesChange() {
        typealias Work = KeepAwakeWorkspaceWork
        typealias Change = ObservedItems<WorkspaceModel, Work>.Change
        typealias Update = ObservedItemsFeed<WorkspaceModel, Work>.Update
        let command = KeepAwakeCommands.Command(sinceMs: 5, outputMs: nil, agent: false, terminal: true)
        let later = KeepAwakeCommands.Command(sinceMs: 9, outputMs: 12, agent: true, terminal: true)
        let idle = Work(agentsWorking: false, commands: [])
        let totals = KeepAwakeWorkTotals()
        totals.apply(Update.items([idle, Work(agentsWorking: true, commands: []), Work(agentsWorking: false, commands: [later])]))
        #expect(totals.agentsWorking)
        #expect(totals.commands.commands == [later])

        // A second workspace works, and gets a command before the third's in the order.
        totals.apply(Update.item(Change(position: 0, old: idle, new: Work(agentsWorking: true, commands: [command]))))
        #expect(totals.commands.commands == [command, later])
        // The first of the two stops: one still works.
        totals.apply(Update.item(Change(position: 1, old: Work(agentsWorking: true, commands: []), new: idle)))
        #expect(totals.agentsWorking)
        // The last one stops, its command still runs.
        let revision = totals.commandsRevision
        totals.apply(Update.item(Change(position: 0, old: Work(agentsWorking: true, commands: [command]), new: Work(agentsWorking: false, commands: [command]))))
        #expect(!totals.agentsWorking)
        #expect(totals.commandsRevision == revision, "a change of the agents alone moved the commands")
        // A pass over the items: what they say now.
        totals.apply(Update.items([Work(agentsWorking: true, commands: [])]))
        #expect(totals.agentsWorking)
        #expect(totals.commands.commands.isEmpty)
        #expect(totals.commandsRevision != revision)
    }
}
