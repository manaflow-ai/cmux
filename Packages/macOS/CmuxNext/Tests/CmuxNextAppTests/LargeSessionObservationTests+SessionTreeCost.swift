@testable import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
import CmuxNextAgentPane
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
        store.apply(snapshot: DaemonTree(workspaces: (1...count).map { workspace -> WorkspaceSnapshot in
            let base = UInt64(workspace) * 10
            var chat = TabSnapshot(surface: SurfaceID(rawValue: base), tabResourceID: ResourceID(rawValue: "tab_\(workspace)_0"),
                                   kind: .conversation, title: "chat \(workspace)", browserRenderer: "frontend")
            chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: LargeSessionFixture.host,
                                                                                  session: treeSession(workspace), harness: nil))
            let pane = PaneSnapshot(id: PaneID(rawValue: base + 1), resourceID: ResourceID(rawValue: "pane_\(workspace)"), tabs: [chat])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(workspace)), layout: .leaf(pane.id), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(workspace)), key: nil,
                                     resourceID: ResourceID(rawValue: "ws_\(workspace)"), name: "w\(workspace)", screens: [screen])
        }))
        return store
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
        ObservationWork.$current.withValue(work) {
            lanes.set(Self.treeSession(probe), Self.treeLane(Self.treeSession(probe), .input))
        }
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
}
