public import CmuxNextBridge
import CmuxNextDaemon
public import CmuxNextDaemonService

extension NewWorkspaceDefaultSlot {
    /// This rule for a create that `daemon` makes: placed by that daemon's own write when it is this Mac's and
    /// serves `workspace-create-place-v1` (``placedByDaemon``, ``carriedPlace``); else as it is, placed by the
    /// daemon's state and the app's move. Another machine's create writes no row in this Mac's order, so the app
    /// places it whatever that daemon serves.
    @MainActor
    public func placed(by daemon: DaemonService) -> NewWorkspaceDefaultSlot {
        var rule = self
        rule.placedByDaemon = daemon.isLocal && daemon.supports(DaemonCapability.workspaceCreatePlace.rawValue) ? daemon.machineID : nil
        return rule
    }
}
