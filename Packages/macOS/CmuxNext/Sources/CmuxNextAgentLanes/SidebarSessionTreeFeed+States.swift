import CmuxNextAgentActivity
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextSidebar

/// What keeps one change from costing the session: a lane's state sets its one workspace's state in the tree, and
/// one workspace's chats go in their place in the joined chats.
extension SidebarSessionTreeFeed {
    /// Each workspace's strongest state among its sessions' lanes (one waiting on you outranks one still running); a
    /// workspace none of whose sessions has a lane has none.
    static func states(of sessions: [SidebarWorkspaceID: [String]],
                       lane: (String) -> AgentActivityLane.State?) -> [SidebarWorkspaceID: SidebarAgentState] {
        var states: [SidebarWorkspaceID: SidebarAgentState] = [:]
        for (id, sessions) in sessions {
            if let state = sessions.compactMap({ lane($0).map(Self.state) }).max() { states[id] = state }
        }
        return states
    }

    /// Keeps the published pass's sessions by workspace, and the workspace of each.
    func keep(_ sessions: [SidebarWorkspaceID: [String]]) {
        guard sessions != ownedSessions else { return }
        ownedSessions = sessions
        var owners: [String: SidebarWorkspaceID] = [:]
        for (id, sessions) in sessions { for session in sessions { owners[session] = id } }
        sessionOwners = owners
    }

    /// One lane's state changed: its workspace's state in the tree is set from that workspace's sessions alone. A
    /// session no listed workspace shows changes nothing; a lane that came or went also changes its links, which
    /// the pass follows.
    func laneStateChanged(_ session: String, lanes: AgentLaneStore, tree: SidebarSessionTree) {
        guard let id = sessionOwners[session], let sessions = ownedSessions[id] else { return }
        ObservationWork.visited(sessions.count, "SidebarSessionTree.state")
        tree.setAgentState(sessions.compactMap { lanes.state(of: $0).map(Self.state) }.max(), for: id)
    }

    /// One workspace's chats changed: they go in their place in the joined chats, with no pass over the list. The
    /// place is the workspace's own while each listed workspace has one place and the place holds the chats given
    /// before; if not, the feed passes over its list as for a change of the list.
    func itemChanged(_ change: ObservedItems<WorkspaceModel, WorkspaceChats>.Change) {
        guard let observed, observed.listsEachIDOnce, joined.chats?.indices.contains(change.position) == true,
              joined.chats?[change.position] == change.old else { return settle() }
        joined.chats?[change.position] = change.new
        // A workspace that shows no agent chat before or after changes nothing the pass reads.
        if !change.old.refs.isEmpty || !change.new.refs.isEmpty { join(joined.chats) }
    }

    /// `chats` as the joined chats, and the workspaces of them that show an agent chat, written when they changed (the
    /// captures' sample badges name every row: with the fixture on, every workspace).
    func join(_ chats: [WorkspaceChats]?) {
        joined.chats = chats
        let withChats = SidebarPullRequestFixture.enabled ? chats : chats?.filter { !$0.refs.isEmpty }
        if joined.withChats != withChats { joined.withChats = withChats }
    }
}
