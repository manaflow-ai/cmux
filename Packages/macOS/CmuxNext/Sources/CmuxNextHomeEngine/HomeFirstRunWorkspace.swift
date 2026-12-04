public import CmuxNextCompat
public import CmuxNextDaemon
public import CmuxNextHome
public import CmuxNextHomeModel

/// One workspace's part of an empty Chief conversation's first-run panel: its agents' glances, and its name when
/// the starter prompts may name it (not a Home workspace, not one still being made).
public nonisolated struct HomeFirstRunWorkspace: Sendable, Equatable {
    /// The workspace's id, for its pull requests.
    public var id: String
    public var agents: [HomeAgentGlance]
    public var starterName: String?

    public init(id: String, agents: [HomeAgentGlance], starterName: String?) {
        self.id = id
        self.agents = agents
        self.starterName = starterName
    }

    /// Each workspace's part while `list` gives the workspaces (nil while the panel cannot show: then no workspace
    /// is read). One observation per workspace: a workspace that changes maps itself again, and its starter name
    /// comes with its agents, so no reader walks the fields of every workspace after one change.
    @MainActor
    public static func feed(list: @escaping @MainActor @Sendable () -> [WorkspaceModel]?,
                            agents: @escaping @MainActor @Sendable (WorkspaceModel) -> [HomeAgentGlance])
        -> ObservedItemsFeed<WorkspaceModel, HomeFirstRunWorkspace> {
        // The object's id: the workspaces of every machine are listed, and two machines can use one workspace id.
        ObservedItemsFeed(list: list, id: { "\(ObjectIdentifier($0))" }, item: { workspace in
            HomeFirstRunWorkspace(id: workspace.id, agents: agents(workspace),
                                  starterName: workspace.kind != "home" && !workspace.isProvisional ? workspace.displayName : nil)
        })
    }

    /// The starter prompts' facts, in list order: the named workspaces, the working and failed agents, and the open
    /// pull requests of the named workspaces (`requests`: a workspace's open ones by its id, as `repository#number`,
    /// each with whether its checks fail).
    public static func starters(_ parts: [HomeFirstRunWorkspace],
                                requests: (String) -> [(name: String, failing: Bool)]) -> HomeStarterContext {
        let named = parts.filter { $0.starterName != nil }
        let agents = parts.flatMap(\.agents)
        let open = named.flatMap { requests($0.id) }
        return HomeStarterContext(workspaces: named.compactMap(\.starterName),
                                  working: agents.filter { $0.status == .working }.map(\.title),
                                  failures: agents.filter { $0.status == .failed }.map(\.title) + open.filter { $0.failing }.map { $0.name },
                                  pullRequests: open.map { $0.name })
    }
}
