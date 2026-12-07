import CmuxNextAgentActivity
import CmuxNextCompat

/// The store's keyed row changes (``WorkspaceRowChanges``). An answer is keyed by a folder or a pull request URL,
/// and a row reads it through its chats' lanes (`SidebarLaneStatus.chip`, the Red CI of ``SidebarSessionTreeFeed/checksFailing(_:)``):
/// the lanes that ask for a changed key name the sessions, and each session names the workspaces showing it.
extension SidebarPullRequestStore {
    /// The answers of `keys` changed (written, cleared or dropped); nothing is reported for none.
    func rowsChanged(_ keys: Set<String>, lanes: AgentLaneStore = .shared) {
        guard !keys.isEmpty else { return }
        for session in lanes.sessions(asking: keys) { WorkspaceRowChanges.shared.changed(session: session) }
    }
}
