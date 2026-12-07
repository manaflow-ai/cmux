public import CmuxNextDaemon
public import CmuxNextTabs

/// Resolves Cloud-fronted chat pairings (`CloudFrontedChats`) between held Cloud workspaces/tabs and the fronting
/// local Mac workspace/tab for sidebar unread dots, notification routing, and attention highlights.
@MainActor
public struct CloudFrontedNotificationRouter {
    public init() {}
    /// The live Cloud tab fronted in place by local Mac tab `tab`, or nil when none.
    /// Reads only `tab`'s own cell in `fronts` so adding or changing another tab's front never wakes this row.
    public static func shown(by tab: TabModel, localMachineID: String, fronts: CloudFrontedChats,
                             store: (String) -> DaemonStore?) -> TabModel? {
        guard tab.agentSession != nil,
              let front = fronts.front(of: AgentTabKey(machine: localMachineID, key: tab.id)) else { return nil }
        return store(front.machine)?.tab(id: front.key)
    }

    /// Every live Cloud tab fronted in place by a tab of `workspace`.
    public static func frontedTabs(in workspace: WorkspaceModel, localMachineID: String, fronts: CloudFrontedChats,
                                   store: (String) -> DaemonStore?) -> [TabModel] {
        guard !fronts.isEmpty else { return [] }
        return workspace.screens.flatMap(\.panes).flatMap(\.tabs).compactMap {
            shown(by: $0, localMachineID: localMachineID, fronts: fronts, store: store)
        }
    }

    /// Whether `workspace` shows an unread dot itself or through a fronted Cloud chat.
    public static func showsUnreadDot(_ workspace: WorkspaceModel, localMachineID: String, fronts: CloudFrontedChats,
                                      store: (String) -> DaemonStore?) -> Bool {
        workspace.showsUnreadDot || frontedTabs(in: workspace, localMachineID: localMachineID, fronts: fronts, store: store).contains(where: \.showsUnread)
    }

    /// Resolves a remote Cloud tab `(tabID, machine)` to the fronting Mac tab, pane, and workspace when fronted in place.
    public static func frontingTarget(tabID: String, machine: String?, localMachineID: String, fronts: CloudFrontedChats,
                                      store: (String) -> DaemonStore?) -> (tab: TabModel, pane: PaneModel, workspace: WorkspaceModel, machine: String?)? {
        guard let machine, !fronts.isEmpty,
              let mac = fronts.mac(showing: AgentTabKey(machine: machine, key: tabID)),
              let macStore = store(mac.machine),
              let macTab = macStore.tab(id: mac.key),
              let macPane = macStore.pane(holding: macTab),
              let macWorkspace = macStore.workspace(containing: macPane.handle) else { return nil }
        return (macTab, macPane, macWorkspace, mac.machine == localMachineID ? nil : mac.machine)
    }

    /// Resolves a held Cloud workspace `(workspaceID, machine)` to the fronting Mac workspace when fronted in place.
    public static func frontingWorkspace(workspaceID: String, machine: String?, fronts: CloudFrontedChats,
                                         store: (String) -> DaemonStore?) -> WorkspaceModel? {
        guard machine != nil, !fronts.isEmpty,
              let mac = fronts.mac(showingWorkspace: workspaceID),
              let macStore = store(mac.machine),
              let macTab = macStore.tab(id: mac.key),
              let macPane = macStore.pane(holding: macTab) else { return nil }
        return macStore.workspace(containing: macPane.handle)
    }

    /// Per-tab lookup closure for sidebar mapping without capturing `fronts` boilerplate at call sites.
    public static func tabLookup(fronts: CloudFrontedChats?, localMachineID: String,
                                 store: @escaping (String) -> DaemonStore?) -> (TabModel) -> TabModel? {
        { tab in fronts.flatMap { shown(by: tab, localMachineID: localMachineID, fronts: $0, store: store) } }
    }

    /// Maps a workspace's tabs to their effective (fronted Cloud or own) tabs and returns extra unread count from fronted Cloud tabs.
    public static func resolveTabs(_ tabs: [TabModel], frontedTab: (TabModel) -> TabModel?) -> (tabs: [TabModel], extraUnread: Int) {
        let effective = tabs.map { frontedTab($0) ?? $0 }
        let extra = zip(tabs, effective).reduce(0) { $0 + ($1.0 !== $1.1 && $1.1.hasUnread && !$1.0.hasUnread ? 1 : 0) }
        return (effective, extra)
    }
}
