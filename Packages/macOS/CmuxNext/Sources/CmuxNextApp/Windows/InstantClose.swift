import CmuxNextSidebar

/// Close Workspace at the press (Lawrence 2026-10-17: "this needs to be instant"; `ClosingWorkspaces` owns the state).
enum InstantClose {
    /// A close the person asked for (`ClosingWorkspaces`): `ids` (one row, or a selection's, `WorkspaceSelectionClose`)
    /// leave their window `window` now, in one sidebar pass, except a row whose leaving would leave no other row of the
    /// room it shows (a window closes with its last workspace, never empty). Returns the ids that left. The selections
    /// move, and `window`'s sidebar (the rows start closing, the next row is selected) and content show it in this turn,
    /// not an observation hop later.
    static func begin(_ ids: [String], in window: String?, windows: WindowManager) -> [String] {
        guard let window, let controller = windows.controller(for: window) else { return [] }
        let state = controller.state, docked = state.dockedWorkspaceIDs
        let room = WindowProfiles.visible(windows.registry.members(of: window), profile: state.profileID, machines: windows.services.machines), freeRoom = room.filter { !docked.contains($0) }
        // Another window on the same space lists these rows too (a shared space): its order before the close, as `room`.
        let machines = windows.services.machines
        let sharing = windows.controllers.count > 1 ? windows.controllers.filter { other in
            other.state.id != window && ids.contains { windows.registry.value.lists($0, in: other.state.id) }
        }.map { other in (other, WindowProfiles.visible(windows.registry.members(of: other.state.id), profile: other.state.profileID, machines: machines).filter { !other.state.dockedWorkspaceIDs.contains($0) }) } : []
        let hidden = ids.filter { ClosingWorkspaces.shared.begin($0, among: docked.contains($0) ? room : freeRoom) }
        guard !hidden.isEmpty else { return [] }
        // Preserve the pre-close order. ClosingWorkspaces hides the rows before
        // repairSelections runs; reconstructing the old order afterward can
        // make a last-row close fall back to the first surviving workspace.
        // A shown docked workspace that closes hands the window back to its stage, never a sidebar neighbor (WindowDocks+Close).
        let stage = state.docks.successor(closing: hidden, shown: state.workspaceID, previous: state.stageWorkspaceID, recency: state.workspaceRecency, listed: room)
        windows.repairSelections(previous: [window: room], preferred: stage.map { [window: [$0]] } ?? [:], only: window, pressed: true) // the press: the close can still be cancelled or refused
        controller.sidebar.sameTurn.syncNow(rows: true)
        controller.showWorkspace(requested: controller.state.workspaceID)
        for (other, order) in sharing {
            windows.repairSelections(previous: [other.state.id: order], only: other.state.id)
            other.sidebar.sameTurn.syncNow(rows: true)
            other.showWorkspace(requested: other.state.workspaceID)
        }
        return hidden
    }
}
