import CmuxNextCompat

/// The store's keyed row changes (``WorkspaceRowChanges``): a lane write names its session (the acpmux session id
/// the lanes are keyed by, a chat tab's `agentSession.session`), so only the workspaces showing that chat map again.
extension AgentLaneStore {
    /// `session`'s lane changed, or what its row reads of the store through it.
    func rowChanged(_ session: String) {
        WorkspaceRowChanges.shared.changed(session: session)
    }

    /// A whole-map write: each session whose lane differs between `old` and `new`, came or went.
    func rowsChanged(from old: [String: AgentActivityLane], to new: [String: AgentActivityLane]) {
        for (session, lane) in new where old[session] != lane { rowChanged(session) }
        for session in old.keys where new[session] == nil { rowChanged(session) }
    }

    /// The watch went up or down (``live``): every row's presence reads it (`keepsWorkspace`).
    func liveChanged() {
        WorkspaceRowChanges.shared.changedAll("agentLanes.live")
    }
}
