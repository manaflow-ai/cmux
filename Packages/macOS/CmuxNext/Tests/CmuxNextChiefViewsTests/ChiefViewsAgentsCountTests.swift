import CmuxNextAgentActivity
@testable import CmuxNextChiefViews
@testable import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextPageContract
import Foundation
import Observation
import Testing

/// The Chief view gallery's `agents_changed` stream and the backdrop's agent glow, in a session of 200 workspaces and
/// in one of 2,000. Each used to read every tab of every workspace (and, for the stream, every lane) inside one
/// observation, so one agent's hook report or one title change mapped the whole session again (1,451 workspaces and
/// ~250 working agents in the session that stalled).
///
/// The count (``ObservationWork``, no clock): what the stream and the glow look at after ONE change. It must be the same
/// small number at both sizes. Each test prints what the old read looked at in that session (every tab, every lane).
@MainActor @Suite(.serialized)
struct ChiefViewsAgentsCountTests {
    typealias JSONValue = CmuxNextPageContract.JSONValue

    /// Terminal agents in the session, whatever its size: the rows the page shows do not grow with the workspaces.
    static let agents = 20
    static let laneCount = 6
    static let tabsPerWorkspace = 2

    /// `workspaces` workspaces of one pane of two terminals in `store`; the first terminal of ``agents`` workspaces,
    /// spread over the session, has a working hook agent.
    private static func session(_ store: DaemonStore, workspaces: Int) throws -> [WorkspaceModel] {
        let snapshots = (1...workspaces).map { workspace in
            let first = UInt64((workspace - 1) * tabsPerWorkspace)
            let tabs = (1...tabsPerWorkspace).map { TabSnapshot(surface: SurfaceID(rawValue: first + UInt64($0)), title: "zsh") }
            let pane = PaneSnapshot(id: PaneID(rawValue: UInt64(workspace)), tabs: tabs)
            let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(workspace)), layout: .leaf(pane.id), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(workspace)), key: WorkspaceKey(rawValue: "views-ws-\(workspace)"),
                                     name: "workspace \(workspace)", screens: [screen])
        }
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: DaemonTree(registryID: "s-local", workspaces: snapshots))
        try #require(store.workspaces.count == workspaces, "fixture: the store has \(store.workspaces.count) of \(workspaces) workspaces")
        for index in agentWorkspaces(workspaces) {
            tab(store.workspaces[index]).setAgent(status(.working))
        }
        return store.workspaces
    }

    /// The places of the workspaces with an agent: ``agents`` of them, spread over the session.
    private static func agentWorkspaces(_ workspaces: Int) -> [Int] {
        (0..<agents).map { $0 * (workspaces / agents) }
    }

    private static func tab(_ workspace: WorkspaceModel) -> TabModel { workspace.screens[0].panes[0].tabs[0] }

    private static func status(_ state: AgentState) -> AgentStatus {
        AgentStatus(surface: SurfaceID(rawValue: 1), state: state, session: "c-1", agent: "claude")
    }

    private static func lane(_ id: String, state: AgentActivityLane.State, step: String? = nil) -> AgentActivityLane {
        AgentActivityLane(id: id, name: id, title: id, peer: nil, parent: nil, state: state, since: nil, error: nil, step: step)
    }

    private static func lanes() -> AgentLaneStore {
        let store = AgentLaneStore()
        store.lanes = Dictionary(uniqueKeysWithValues: (0..<laneCount).map { ("lane-\($0)", lane("lane-\($0)", state: .working)) })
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

    /// The stream's events.
    @MainActor private final class Events {
        var replies: [JSONValue] = []
    }

    private static func rows(_ reply: JSONValue?) -> [JSONValue] { reply?["agents"]?.arrayValue ?? [] }

    /// One terminal agent that starts waiting, one agent tab's new title and one lane's new state each re-map their
    /// own workspace or lane, and the page gets every row as a full read gives them.
    @Test(.timeLimit(.minutes(3)), arguments: [200, 2_000])
    func oneAgentsChangeMapsItsWorkspaceOrLaneOnly(workspaces: Int) async throws {
        let store = DaemonStore()
        let models = try Self.session(store, workspaces: workspaces)
        let lanes = Self.lanes()
        let local: ChiefViewsHost.Machine = (id: "local", isLocal: true, name: { nil })
        let pairs = models.map { ($0, local) }
        let feed = ChiefViewsAgentsFeed(lanes: lanes, workspaces: { pairs })
        let events = Events()
        let work = ObservationWork()
        ObservationWork.$current.withValue(work) { feed.start { events.replies.append($0) } }
        defer { feed.stop() }
        try #require(await Self.until {
            work.byStep["ChiefViewsAgentsFeed.workspaces"] == workspaces && work.byStep["ChiefViewsAgentsFeed.lanes"] == Self.laneCount
        }, "fixture: the feed never read \(workspaces) workspaces and \(Self.laneCount) lanes: \(work.byStep)")
        #expect(events.replies.isEmpty, "the first rows are the page's own read, not an event")
        let full = { ChiefViewsPageProvider.reply(ChiefViewsAgent.current(lanes: lanes, workspaces: pairs)) }
        let oldRead = workspaces * Self.tabsPerWorkspace + Self.laneCount

        // 1. A terminal agent in the middle of the session waits on the person.
        let middle = models[Self.agentWorkspaces(workspaces)[Self.agents / 2]]
        work.reset()
        Self.tab(middle).setAgent(Self.status(.blocked))
        try #require(await Self.until { events.replies.count == 1 }, "the page never heard the agent wait")
        var steps = work.byStep
        print("chief views, \(workspaces) workspaces, one terminal agent waits: workspaces mapped \(steps["ObservedItems.map"] ?? 0), listed \(steps["ObservedItems.list"] ?? 0), rows' workspaces joined \(steps["ChiefViewsAgentsFeed.reply"] ?? 0) (the old read: \(oldRead) tabs and lanes)")
        #expect(steps["ObservedItems.map"] == 1, "one agent's change mapped \(steps["ObservedItems.map"] ?? 0) workspaces: \(steps)")
        #expect(steps["ObservedItems.list"] == nil, "one agent's change passed over the workspace list: \(steps)")
        #expect(steps["ChiefViewsAgentsFeed.workspace"] == 1 && steps["ChiefViewsAgentsFeed.workspaces"] == nil, "\(steps)")
        #expect(steps["ChiefViewsAgentsFeed.reply"] == Self.agents, "the reply joined \(steps["ChiefViewsAgentsFeed.reply"] ?? 0) workspaces, not the \(Self.agents) with an agent")
        #expect(steps["ChiefViewsAgentsFeed.laneKeys"] == nil, "a terminal's change read the lanes: \(steps)")
        #expect(events.replies.last == full())
        #expect(Self.rows(events.replies.last).contains { $0["id"] == .string(Self.tab(middle).id) && $0["state"] == "waiting" })

        // 2. The same agent's tab gets a new title.
        work.reset()
        Self.tab(middle).setTitle("Fixing the build", activity: nil)
        try #require(await Self.until { events.replies.count == 2 }, "the page never heard the new title")
        steps = work.byStep
        print("chief views, \(workspaces) workspaces, one agent tab's title: workspaces mapped \(steps["ObservedItems.map"] ?? 0), listed \(steps["ObservedItems.list"] ?? 0) (the old read: \(oldRead))")
        #expect(steps["ObservedItems.map"] == 1 && steps["ObservedItems.list"] == nil, "\(steps)")
        #expect(events.replies.last == full())
        #expect(Self.rows(events.replies.last).contains { $0["title"] == "Fixing the build" })

        // 3. A lane waits on the person: its own cell re-maps it; the lane keys are read once, no workspace is.
        work.reset()
        lanes.set("lane-3", Self.lane("lane-3", state: .input))
        try #require(await Self.until { events.replies.count == 3 }, "the page never heard the lane wait")
        steps = work.byStep
        print("chief views, \(workspaces) workspaces, one lane waits: lanes mapped \(steps["ObservedItems.map"] ?? 0), lane keys read \(steps["ChiefViewsAgentsFeed.laneKeys"] ?? 0), workspaces looked at \(steps["ChiefViewsAgentsFeed.workspace"] ?? 0) (the old read: \(oldRead))")
        #expect(steps["ObservedItems.map"] == 1, "one lane's change mapped \(steps["ObservedItems.map"] ?? 0) items: \(steps)")
        #expect(steps["ChiefViewsAgentsFeed.lane"] == 1 && steps["ChiefViewsAgentsFeed.lanes"] == nil, "\(steps)")
        #expect((steps["ChiefViewsAgentsFeed.laneKeys"] ?? 0) <= Self.laneCount, "\(steps)")
        #expect(steps["ChiefViewsAgentsFeed.workspace"] == nil && steps["ObservedItems.list"] == nil, "a lane's change read workspaces: \(steps)")
        #expect(events.replies.last == full())

        // 4. A step of a lane's output (same shape): only its row.
        work.reset()
        lanes.set("lane-2", Self.lane("lane-2", state: .working, step: "Reading"))
        try #require(await Self.until { events.replies.count == 4 }, "the page never heard the step")
        steps = work.byStep
        #expect(steps["ObservedItems.map"] == 1 && steps["ChiefViewsAgentsFeed.workspace"] == nil, "\(steps)")
        lanes.noticeSteps()
        #expect(events.replies.last == full())
    }

    /// The backdrop's glow follows the terminal agents one workspace at a time: one agent that starts waiting adjusts
    /// the counts by its workspace, never by a pass over the session.
    @Test(.timeLimit(.minutes(3)), arguments: [200, 2_000])
    func oneTerminalAgentThatWaitsAdjustsTheGlowByItsWorkspaceOnly(workspaces: Int) async throws {
        let store = DaemonStore()
        let models = try Self.session(store, workspaces: workspaces)
        let local: ChiefViewsHost.Machine = (id: "local", isLocal: true, name: { "this-mac" })
        let pairs = models.map { ($0, local) }
        let terminals = AgentGlowTerminals(enabled: { true }, workspaces: { pairs })
        let work = ObservationWork()
        ObservationWork.$current.withValue(work) { terminals.start() }
        defer { terminals.stop() }
        try #require(await Self.until { work.byStep["AgentGlowTerminals.items"] == workspaces },
                     "fixture: the glow never read \(workspaces) workspaces: \(work.byStep)")
        #expect(terminals.agents == [.init(machine: "this-mac", level: .working)])

        let middle = models[Self.agentWorkspaces(workspaces)[Self.agents / 2]]
        work.reset()
        Self.tab(middle).setAgent(Self.status(.blocked))
        try #require(await Self.until { terminals.agents.contains(.init(machine: "this-mac", level: .needsYou)) },
                     "the glow never heard the agent wait")
        let steps = work.byStep
        print("agent glow, \(workspaces) workspaces, one terminal agent waits: workspaces mapped \(steps["ObservedItems.map"] ?? 0), listed \(steps["ObservedItems.list"] ?? 0), counts adjusted \(steps["AgentGlowTerminals.item"] ?? 0) (the old read: \(workspaces * Self.tabsPerWorkspace) tabs)")
        #expect(steps["ObservedItems.map"] == 1, "\(steps)")
        #expect(steps["ObservedItems.list"] == nil && steps["AgentGlowTerminals.items"] == nil, "\(steps)")
        #expect(steps["AgentGlowTerminals.item"] == 1, "\(steps)")
        // The same agents as a full read gives.
        let full = Set(BackdropAgentGlow.Agent.current(workspaces: pairs, localMachine: "this-mac",
                                                       lanes: AgentLaneStore()))
        #expect(terminals.agents == full)

        // Every agent stops: the machine has no agent left.
        for index in Self.agentWorkspaces(workspaces) { Self.tab(models[index]).setAgent(Self.status(.idle)) }
        try #require(await Self.until { terminals.agents.isEmpty }, "the glow kept an agent that stopped")
    }

    @Observable @MainActor fileprivate final class MachineLabel {
        var name: String?
        init(_ name: String?) { self.name = name }
    }

    /// A machine rename wakes the workspace's own observation and updates the glow without re-listing workspaces.
    @Test(.timeLimit(.minutes(1)))
    func machineNameChangeReMapsWorkspaceWithoutReListing() async throws {
        let store = DaemonStore()
        let models = try Self.session(store, workspaces: 20)
        let label = MachineLabel("dev-old")
        let machine: ChiefViewsHost.Machine = (id: "ssh-1", isLocal: false, name: { label.name })
        let pairs = models.map { ($0, machine) }
        let terminals = AgentGlowTerminals(enabled: { true }, workspaces: { pairs })
        let work = ObservationWork()
        ObservationWork.$current.withValue(work) { terminals.start() }
        defer { terminals.stop() }
        try #require(await Self.until { terminals.agents == [.init(machine: "dev-old", level: .working)] })

        work.reset()
        label.name = "dev-renamed"
        try #require(await Self.until { terminals.agents == [.init(machine: "dev-renamed", level: .working)] },
                     "glow kept stale machine name: \(terminals.agents)")
        #expect(work.byStep["ObservedItems.list"] == nil, "machine rename re-listed workspaces: \(work.byStep)")
    }
}
