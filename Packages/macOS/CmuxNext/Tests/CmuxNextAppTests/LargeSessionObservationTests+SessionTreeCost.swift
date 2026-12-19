@testable import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextSidebar
import Foundation
import Testing

/// What one change costs the session tree's feed, counted (``ObservationWork``), at 200 and 2,000 workspaces: in a
/// NIGHTLY with 1,451 workspaces and about 200 working agents the feed's pass was the largest signposted main-thread
/// pass at rest (1,183 ms over 223 runs in 60 s), because an agent that starts or ends a turn changed its lane's
/// links, and the pass that reads them walks every workspace.
extension LargeSessionObservationTests {
    private nonisolated static func treeSession(_ workspace: Int) -> String { "s-\(workspace)" }

    /// A store of `count` workspaces, each with one agent chat (session `s-<w>` on ``LargeSessionFixture/host``).
    private static func chatStore(_ count: Int) -> DaemonStore {
        let store = DaemonStore()
        _ = store.apply(.connected(DaemonIdentity(generation: "tree-cost"), generationChanged: true))
        store.apply(snapshot: DaemonTree(workspaces: (1...count).map { chatWorkspace($0) }))
        return store
    }

    /// Workspace `workspace` with one agent chat, session `session` (default `s-<w>`).
    private static func chatWorkspace(_ workspace: Int, session: String? = nil) -> WorkspaceSnapshot {
        let base = UInt64(workspace) * 10
        var chat = TabSnapshot(surface: SurfaceID(rawValue: base), tabResourceID: ResourceID(rawValue: "tab_\(workspace)_0"),
                               kind: .conversation, title: "chat \(workspace)", browserRenderer: "frontend")
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: LargeSessionFixture.host,
                                                                              session: session ?? treeSession(workspace), harness: nil))
        let pane = PaneSnapshot(id: PaneID(rawValue: base + 1), resourceID: ResourceID(rawValue: "pane_\(workspace)"), tabs: [chat])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(workspace)), layout: .leaf(pane.id), panes: [pane])
        return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(workspace)), key: nil,
                                 resourceID: ResourceID(rawValue: "ws_\(workspace)"), name: "w\(workspace)", screens: [screen])
    }

    private static func treeLane(_ session: String, _ state: AgentActivityLane.State) -> AgentActivityLane {
        AgentActivityLane(id: session, name: session, title: session, peer: nil, parent: nil, state: state, since: nil, error: nil)
    }

    /// One agent starts waiting on the person (its lane's state changes), then one chat moves to another session:
    /// neither walks the session. The state change reads its own workspace's sessions and the tree gets that one
    /// workspace's state; the chat's change maps its own workspace and puts it in its place in the joined chats.
    @Test(.timeLimit(.minutes(3)), arguments: [200, 2_000])
    func sessionTreeChangeOfOneWorkspaceDoesNotWalkTheSession(workspaces count: Int) async throws {
        let store = Self.chatStore(count)
        let saved = DesignSettings.shared.sidebarSections
        DesignSettings.shared.sidebarSections.sessionTree = true
        defer { DesignSettings.shared.sidebarSections = saved }
        let tree = SidebarSessionTree(defaults: UserDefaults(suiteName: "tree-cost-\(UUID().uuidString)")!, showsStarted: true)
        let lanes = AgentLaneStore()
        for workspace in 1...count { lanes.set(Self.treeSession(workspace), Self.treeLane(Self.treeSession(workspace), .working)) }
        lanes.live = true
        let feed = SidebarSessionTreeFeed(recordedParents: AgentSessionParents(defaults: nil))
        let work = ObservationWork()
        ObservationWork.$current.withValue(work) {
            feed.start(workspaces: { [store] in store.workspaces }, localHost: LargeSessionFixture.host,
                       lanes: lanes, remote: RemoteAgentSessionLinks(), tree: tree)
        }
        let probe = count / 2
        let probeID = SidebarWorkspaceID(store.workspaces[probe - 1].id)
        await LargeSessionFixture.until { tree.state?.states.count == count }
        try #require(tree.state?.states.count == count, "fixture: the tree has \(tree.state?.states.count ?? -1) of \(count) agent states")
        try #require(tree.state?.states[probeID] == .running)
        await LargeSessionFixture.drainMain()

        // 1. One agent starts waiting on the person.
        work.reset()
        // Which observations the write wakes, by site: the pass's stream must not be one of them.
        let wakes = ObservationWakes()
        ObservationWakes.$current.withValue(wakes) {
            ObservationWork.$current.withValue(work) {
                lanes.set(Self.treeSession(probe), Self.treeLane(Self.treeSession(probe), .input))
            }
        }
        print("session-tree-cost workspaces=\(count) change=agent-state wakes_by_site=\(wakes.bySite.sorted { $0.key < $1.key })")
        let passWakes = wakes.bySite.filter { $0.key.hasPrefix("CmuxNextAgentLanes/SidebarSessionTreeFeed") }
        #expect(passWakes.isEmpty, "one agent's state change woke the session tree's observations: \(passWakes)")
        await LargeSessionFixture.until { tree.state?.states[probeID] == .blocked }
        await LargeSessionFixture.drainMain()
        #expect(tree.state?.states[probeID] == .blocked, "the tree did not follow the agent's state")
        #expect(tree.state?.states.count == count)
        let stateWalk = work.byStep["SidebarSessionTree.pass", default: 0]
        print("session-tree-cost workspaces=\(count) change=agent-state pass_workspaces_walked=\(stateWalk) by_step=\(work.byStep.sorted { $0.key < $1.key })")
        #expect(stateWalk == 0, "one agent's state change walked \(stateWalk) workspaces of \(count) in the session tree's pass")

        // 2. One chat moves to another session.
        work.reset()
        let moved = "\(Self.treeSession(probe))-moved"
        let tab = try #require(store.workspaces[probe - 1].screens.flatMap(\.panes).flatMap(\.tabs).first)
        tab.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: LargeSessionFixture.host, session: moved, harness: nil))
        await LargeSessionFixture.until { feed.workspaces(showing: [moved]).count == 1 }
        await LargeSessionFixture.drainMain()
        #expect(feed.workspaces(showing: [moved]) == [probeID: moved], "the feed did not follow the chat's session")
        let listWalk = work.byStep["ObservedItems.list", default: 0], mapped = work.byStep["ObservedItems.map", default: 0]
        print("session-tree-cost workspaces=\(count) change=chat-session list_models_walked=\(listWalk) models_mapped=\(mapped) by_step=\(work.byStep.sorted { $0.key < $1.key })")
        #expect(listWalk == 0, "one chat's change walked \(listWalk) listed workspaces of \(count)")
        #expect(mapped == 1, "one chat's change mapped \(mapped) workspaces")
    }

    /// A Cmd-N at 200 and 2,000 workspaces: a new workspace with no agent chat joins the list, and one whose chat is
    /// another session's closes it again. Neither changes what the tree shows, so neither walks the session in the
    /// tree's pass (each walked every listed workspace, in the press's main-thread turn of a test build's first
    /// Cmd-N after launch). A workspace that comes with an agent chat still reaches the tree.
    @Test(.timeLimit(.minutes(3)), arguments: [200, 2_000])
    func aNewWorkspaceWithNoAgentChatDoesNotWalkTheSessionTree(workspaces count: Int) async throws {
        let store = Self.chatStore(count)
        let saved = DesignSettings.shared.sidebarSections
        DesignSettings.shared.sidebarSections.sessionTree = true
        defer { DesignSettings.shared.sidebarSections = saved }
        let tree = SidebarSessionTree(defaults: UserDefaults(suiteName: "tree-new-\(UUID().uuidString)")!, showsStarted: true)
        let lanes = AgentLaneStore()
        for workspace in 1...count { lanes.set(Self.treeSession(workspace), Self.treeLane(Self.treeSession(workspace), .working)) }
        lanes.live = true
        let feed = SidebarSessionTreeFeed(recordedParents: AgentSessionParents(defaults: nil))
        let work = ObservationWork()
        ObservationWork.$current.withValue(work) {
            feed.start(workspaces: { [store] in store.workspaces }, localHost: LargeSessionFixture.host,
                       lanes: lanes, remote: RemoteAgentSessionLinks(), tree: tree)
        }
        await LargeSessionFixture.until { tree.state?.states.count == count }
        try #require(tree.state?.states.count == count)
        await LargeSessionFixture.drainMain()

        // A Cmd-N: one empty workspace at the top of the list.
        work.reset()
        var snapshots = (1...count).map { Self.chatWorkspace($0) }
        snapshots.insert(WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(count + 1)), key: nil,
                                           resourceID: ResourceID(rawValue: "ws_new"), name: "new", screens: []), at: 0)
        store.apply(snapshot: DaemonTree(workspaces: snapshots))
        await LargeSessionFixture.until { store.workspaces.count == count + 1 }
        await LargeSessionFixture.drainMain()
        let walked = work.byStep["SidebarSessionTree.pass", default: 0]
        print("session-tree-cost workspaces=\(count) change=new-empty-workspace pass_workspaces_walked=\(walked)")
        #expect(walked == 0, "a new workspace with no agent chat walked \(walked) workspaces of \(count) in the tree's pass")
        #expect(tree.state?.states.count == count, "the tree changed for a workspace with no agent chat")

        // A workspace with an agent chat still reaches the tree.
        let session = Self.treeSession(count + 2)
        lanes.set(session, Self.treeLane(session, .input))
        snapshots.insert(Self.chatWorkspace(count + 2, session: session), at: 0)
        store.apply(snapshot: DaemonTree(workspaces: snapshots))
        await LargeSessionFixture.until { tree.state?.states.count == count + 1 }
        #expect(tree.state?.states.count == count + 1, "a new workspace with an agent chat did not reach the tree")
        #expect(feed.workspaces(showing: [session]).count == 1)
    }

    /// One workspace's state set in the live tree is what a write of the whole tree with that state gives: the same
    /// value, `statesRevision` for a plain state and `shapeRevision` when the workspace starts or stops needing the
    /// person, and nothing for the same state or while the tree is off.
    @Test func settingOneAgentStateMatchesAWriteOfTheTree() {
        let a = SidebarWorkspaceID("a"), b = SidebarWorkspaceID("b")
        let tree = SidebarSessionTree(defaults: UserDefaults(suiteName: "tree-state-\(UUID().uuidString)")!, showsStarted: true)
        tree.setAgentState(.running, for: a)
        #expect(tree.state == nil, "a state written into a tree that is off")
        tree.state = SidebarSessionTreeState(parents: [b: a], states: [a: .running, b: .idle])
        var (shape, states) = (tree.shapeRevision, tree.statesRevision)

        tree.setAgentState(.idle, for: a)
        #expect(tree.state == SidebarSessionTreeState(parents: [b: a], states: [a: .idle, b: .idle]))
        #expect((tree.shapeRevision, tree.statesRevision) == (shape, states + 1))
        (shape, states) = (tree.shapeRevision, tree.statesRevision)

        tree.setAgentState(.idle, for: a)
        #expect((tree.shapeRevision, tree.statesRevision) == (shape, states), "the same state moved a revision")

        tree.setAgentState(.blocked, for: b)
        #expect(tree.state == SidebarSessionTreeState(parents: [b: a], states: [a: .idle, b: .blocked]))
        #expect(tree.state?.needsPerson == [b])
        #expect((tree.shapeRevision, tree.statesRevision) == (shape + 1, states), "starting to need the person is a shape change")
        (shape, states) = (tree.shapeRevision, tree.statesRevision)

        tree.setAgentState(nil, for: b)
        #expect(tree.state == SidebarSessionTreeState(parents: [b: a], states: [a: .idle]))
        #expect(tree.state?.needsPerson == [])
        #expect((tree.shapeRevision, tree.statesRevision) == (shape + 1, states))
    }

    /// The lane store tells a state watcher of the one session whose state changed, for a single write and a write
    /// of the whole map, and not of a step; `ties` is the links without the state.
    @Test func laneStoreTellsStateWatchersOfTheChangedSession() {
        let lanes = AgentLaneStore()
        var told: [String] = []
        let watcher = lanes.watchStates { told.append($0) }
        lanes.set("one", Self.treeLane("one", .working))
        lanes.set("two", Self.treeLane("two", .idle))
        #expect(told == ["one", "two"])
        #expect(lanes.ties("one") != nil && lanes.ties("one") == lanes.ties("two"), "ties differ by the state alone")
        told = []
        lanes.set("one", AgentActivityLane(id: "one", name: "one", title: "one", peer: nil, parent: nil, state: .working,
                                           since: nil, error: nil, step: "reading"))
        #expect(told.isEmpty, "a step of a session's output told the state watchers")
        lanes.set("one", Self.treeLane("one", .input))
        #expect(told == ["one"])
        #expect(lanes.state(of: "one") == .input)
        #expect(lanes.ties("one")?.state == .idle)
        told = []
        lanes.lanes = ["two": Self.treeLane("two", .working), "three": Self.treeLane("three", .idle)]
        #expect(Set(told) == ["one", "two", "three"])
        told = []
        lanes.removeStateWatcher(watcher)
        lanes.set("two", nil)
        #expect(told.isEmpty)
    }
}
