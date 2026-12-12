public import CmuxNextAgentActivity
public import CmuxNextBridge
public import CmuxNextDaemon

/// The acpmux lanes (`AgentLaneStore`, from `_acpmux/watch`) of a workspace's agent chat tabs on
/// this Mac: a chat whose session lives on this Mac's acpmux (`turns.localHost`) and whose lane
/// acpmux keeps here, not a mirrored peer's. Every harness's chats are acpmux sessions, so no
/// brand decides anything here. Read inside a row's mapping, so a change of one of the row's own
/// lanes maps that row again, and another session's change does not (`AgentLaneStore.lane(_:)`).
@MainActor
enum SidebarLocalLanes {
    /// `workspace`'s lanes in tab order; empty when no tab shows a session acpmux knows a lane for.
    static func lanes(_ workspace: WorkspaceModel, lanes: AgentLaneStore, turns: AgentTurnStateStore) -> [AgentActivityLane] {
        guard let host = turns.localHost else { return [] }
        return workspace.screens.flatMap(\.panes).flatMap(\.tabs).compactMap { tab in
            guard let ref = tab.agentSession, let session = ref.session, ref.host == host,
                  let lane = lanes.lane(session), lane.peer == nil else { return nil }
            return lane
        }
    }
}

public extension AgentLaneStore {
    /// Whether a workspace still has a local acpmux session that is not known to be gone. A purged
    /// or closed session can leave its conversation tab in the daemon tree for a short time; it must
    /// not keep a sidebar row alive. Only a session whose end this store saw while the watch was live
    /// (`AgentLaneStore.sawEnd(of:)`) counts as gone: one merely missing from the watch (a reconnect's
    /// first page while acpmux reloads its chats, a chat started during a gap, a page that raced the
    /// tab's binding) keeps its row, so the person's own chat never drops out of the sidebar
    /// (Leo 2026-11-30: "sometimes this entire workspace just seems to disappear from teh sidebar").
    /// Through a watch gap the ended sessions stay ended, so a gone session's workspace does not show
    /// again (ask-71821f1cda). Before the first page nothing has ended, so every row stays.
    func keepsWorkspace(_ workspace: WorkspaceModel, turns: AgentTurnStateStore) -> Bool {
        guard let host = turns.localHost else { return true }
        // One walk, no flattened copies. A workspace can mix a stale local agent tab with a live terminal or a
        // remote agent tab: only purge a row when every tab is a local agent ref; otherwise there is still content
        // this row must represent. No tabs: nothing to judge, it stays.
        var localSessions: [String] = []
        for screen in workspace.screens {
            for pane in screen.panes {
                for tab in pane.tabs {
                    guard let ref = tab.agentSession, ref.host == host, let session = ref.session else { return true }
                    localSessions.append(session)
                }
            }
        }
        guard !localSessions.isEmpty else { return true }
        // The cell read first: a session's end flips it, so this reruns when the answer can change.
        return localSessions.contains { sessionIsLive($0) || !sawEnd(of: $0) }
    }
}
