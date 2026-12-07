public import CmuxNextAgentActivity
public import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextCompat
public import CmuxNextDaemon
import CmuxNextDesign
public import CmuxNextSidebar

extension SidebarSessionTreeFeed {
    /// Zero-per-workspace-Task startup driven directly from each store's O(1) sparse `agentSessionTabs` index.
    public func start(stores: @escaping @MainActor @Sendable () -> [DaemonStore], localHost: String?,
                      lanes: AgentLaneStore = .shared, remote: RemoteAgentSessionLinks = .shared,
                      recorded: AgentSessionParents? = nil, tree: SidebarSessionTree = .shared) {
        guard task == nil else { return }
        self.localHost = localHost
        let storedParents = recorded ?? self.recordedParents
        let pullRequests = pullRequests
        let fixture = SidebarPullRequestFixture.enabled
        let joined = joined
        listTask = Task { [weak self] in
            for await chats in ObservationStream({ () -> [WorkspaceChats] in
                var byWorkspace: [SidebarWorkspaceID: WorkspaceChats] = [:]
                var order: [SidebarWorkspaceID] = []
                for store in stores() {
                    for entry in store.sparse.agentSessionTabs {
                        guard let ref = entry.tab.agentSession else { continue }
                        let wsID = SidebarWorkspaceID(entry.workspace.id)
                        if byWorkspace[wsID] == nil {
                            order.append(wsID)
                            byWorkspace[wsID] = WorkspaceChats(id: wsID, refs: [], name: fixture ? entry.workspace.name : nil)
                        }
                        byWorkspace[wsID]?.refs.append(ref)
                    }
                }
                return order.compactMap { byWorkspace[$0] }
            }) {
                guard self != nil else { return }
                var next = chats
                if fixture {
                    let existing = Set(next.map(\.id))
                    for store in stores() {
                        for ws in store.workspaces {
                            let wsID = SidebarWorkspaceID(ws.id)
                            if !existing.contains(wsID) { next.append(WorkspaceChats(id: wsID, refs: [], name: ws.name)) }
                        }
                    }
                }
                if joined.chats != next { joined.chats = next }
            }
        }
        task = Task {
            for await pass in ObservationStream({ () -> Pass? in
                let sections = DesignSettings.shared.sidebarSections
                let reads = Self.readsPullRequests(sections) || Self.readsBadges(sections), nests = true
                let lanesLive = lanes.live, held = lanesLive || !nests ? [:] : tree.savedParents
                guard let listed = joined.chats else {
                    guard !held.isEmpty else { return nil }
                    var pass = Self.shaped(Pass(state: SidebarSessionTreeState(parents: held), asks: []),
                                           sessionTree: sections.sessionTree, nests: nests, reads: false)
                    pass.lanesLive = false
                    return pass
                }
                let chats = listed.map { ($0.id, $0.refs) }
                var links: [String: AgentLaneLinks] = [:]
                for (_, refs) in chats {
                    for ref in refs where ref.host == localHost {
                        if let session = ref.session, let link = lanes.links(session) { links[session] = link }
                    }
                }
                var pass = Self.pass(chats, links: links, remoteParentsByHost: remote.parentsByHost,
                                     hostAliases: remote.hostAliases, recordedParents: storedParents.parents,
                                     localHost: localHost, pullRequests: reads ? pullRequests.answers : [:])
                pass.state.parents = Self.holding(pass.state.parents, saved: held)
                pass.lanesLive = lanesLive
                pass = Self.shaped(pass, sessionTree: sections.sessionTree, nests: nests, reads: reads)
                if fixture, pass.readsPullRequests {
                    (pass.state.pullRequests, pass.asks) = (SidebarPullRequestFixture.badges(listed.map { (id: $0.id, name: $0.name ?? "") }), [])
                }
                return pass
            }) {
                Self.publish(pass, to: tree)
                if let pass, pass.lanesLive { tree.savedParents = pass.state.parents }
                if let pass, pass.readsPullRequests, !fixture { pullRequests.refresh(pass.asks) } else { pullRequests.stop() }
            }
        }
    }
}
