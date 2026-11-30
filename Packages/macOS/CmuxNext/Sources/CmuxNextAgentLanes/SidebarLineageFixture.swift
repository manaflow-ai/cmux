public import CmuxNextDaemon
import CmuxNextSidebar

/// Captures (`debug.sidebar_rows {lineage_fixture: {child: parent}}`): marks local workspaces as started by an agent, so
/// a capture slot, which runs no agents, shows how an agent-started row draws with `sidebar.showAgentSessions` off.
@MainActor
public struct SidebarLineageFixture {
    public init() {}
    /// Pins `pairs` (child to parent, each a workspace's name or id in `workspaces`) over every pass of the tree's feed;
    /// an empty map takes them back. Returns how many it pinned.
    public static func pin(_ pairs: [String: String], in workspaces: [WorkspaceModel]) -> Int {
        let id = { (name: String) in WorkspaceID(workspaces.first { $0.name == name }?.id ?? name) }
        let tree = SidebarSessionTree.shared
        tree.fixtureParents = Dictionary(pairs.map { (id($0.key), id($0.value)) }) { first, _ in first }
        tree.state = tree.pinningFixture(tree.state)
        return tree.fixtureParents.count
    }
}
