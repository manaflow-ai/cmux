import CmuxNextAgentLanes

/// The sidebar session tree at launch. No agent daemon feeds it lanes now, so the lineage the
/// last run saved is dropped; the DEBUG pull-request fixture still starts the tree for its
/// sample badges.
enum SessionTreeStart {
    @MainActor
    static func start(for services: AppServices) {
        SidebarSessionTreeFeed.shared.dropSavedLineage()
        if SidebarPullRequestFixture.enabled {
            SidebarSessionTreeFeed.shared.start(workspaces: { services.machines.allWorkspaces.map { $0.0 } }, localHost: nil)
        }
    }
}
