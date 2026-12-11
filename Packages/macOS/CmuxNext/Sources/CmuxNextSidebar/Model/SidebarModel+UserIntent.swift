/// Who asked for a sidebar change (calm-sidebar-movement, Lawrence 2026-10-20: "my sidebar is moving
/// too much and it shows me the animation when it moves. It distracts me").
///
/// A change this app's user asked for (a click, a drag, a menu, the palette, a shortcut) may move
/// rows on a spring. A change nobody here asked for (an agent's status, a title, a new workspace
/// from the CLI, a group an agent fills, another client) shows in place, with no motion.
public extension SidebarModel {
    /// How long after a user's request its change may still arrive (a daemon round trip under load
    /// takes up to about a second) and move rows on a spring.
    static let userIntentWindow: Duration = .seconds(2)

    /// This app's user asked for a sidebar change: the change that shows it may animate.
    func noteUserIntent() { userIntentAt = userIntentClock() }

    /// Whether a change shown now follows a user's request (`noteUserIntent`) closely enough to animate.
    var followsUserIntent: Bool {
        guard let userIntentAt else { return false }
        return userIntentClock() - userIntentAt <= Self.userIntentWindow
    }

    /// This app's user asked for workspace `id` (Cmd-N, before the daemon lists it): its row is theirs, and shows whole
    /// whichever path places it (`isPersonsOwnNewRow`), also before the selection reaches it.
    func noteRequested(_ id: WorkspaceID) {
        let now = userIntentClock()
        requestedWorkspaces = requestedWorkspaces.filter { now - $0.value <= Self.userIntentWindow }
        requestedWorkspaces[id] = now
        noteUserIntent()
    }

    /// Whether the row of workspace `id`, new now, is the person's own: within a request's window, they asked for it
    /// (`noteRequested`) or it is `selected`. Such a row is never faded in (`SidebarOwnRowWhole`).
    func isPersonsOwnNewRow(_ id: WorkspaceID, selected: Bool) -> Bool {
        guard followsUserIntent else { return false }
        if selected { return true }
        guard let at = requestedWorkspaces[id] else { return false }
        return userIntentClock() - at <= Self.userIntentWindow
    }
}
