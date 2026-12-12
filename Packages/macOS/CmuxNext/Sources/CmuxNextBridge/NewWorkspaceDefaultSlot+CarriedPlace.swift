public import CmuxNextDaemon
import CmuxNextSettings

// The one-write create (`workspace-create-place-v1`). A new workspace was written twice: the daemon placed it by its
// own active workspace, which follows the last create of any client and not the row a window shows, and the app's
// `move` then corrected it. The row was first written into the group of the create before it and then moved; made
// from a loose row after a create in a group, it stayed in that group, because the app sent no move for a slot it
// took for the daemon's. With the capability the create carries this rule's own facts, the daemon places the
// workspace once by them, and the app sends no move.
extension NewWorkspaceDefaultSlot {
    /// What the create carries, so the daemon places the workspace by this rule: the workspace the window showed at
    /// the press and the setting. Nil when no daemon places by it (``placedByDaemon``): the create carries nothing
    /// and is placed as before.
    public var carriedPlace: WorkspaceCreatePlace? {
        guard placedByDaemon != nil else { return nil }
        let setting: WorkspaceCreatePlace.Placement = switch placement {
        case .top: .top
        case .afterCurrent: .afterCurrent
        case .bottom: .bottom
        }
        return WorkspaceCreatePlace(current: current, placement: setting)
    }

    /// Whether the daemon's one write is this rule's slot: its create carried a row of that daemon's own list, or
    /// none (a top page). A current row shown in a band of the layout (pinned, a custom section; `currentMachine`
    /// is nil for it) or on another machine keeps the app's rule: the daemon knows no place for a new workspace
    /// beside such a row, and puts it at the setting's top-level place.
    public var restsAtDaemonsPlace: Bool {
        guard let placedByDaemon else { return false }
        return current == nil || currentMachine == placedByDaemon
    }
}
