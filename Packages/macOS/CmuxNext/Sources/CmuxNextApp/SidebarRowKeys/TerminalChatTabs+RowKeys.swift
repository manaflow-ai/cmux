import CmuxNextAgentLanes
import CmuxNextCompat
import CmuxNextDaemon

/// The look a terminal keeps for its conversation (`TerminalChatTabs.faces`) is what its tab's title rule reads, and
/// so its workspace's sidebar row. The map lives in CmuxNextAgentLanes and is sparse (a first look or a dropped one
/// woke every row through its key set), so the app's writes go through here: each names the terminal's workspace when
/// the look on its surface is another one after it.
extension TerminalChatTabs {
    /// Runs `write`, a write of the look on `surface` (`keep`, `dropFace`, `put(back:)`), and names its workspace.
    func naming(_ surface: SurfaceID, _ write: (TerminalChatTabs) -> Void) {
        let before = look(on: surface)
        write(self)
        if look(on: surface) != before { WorkspaceRowChanges.shared.changed(surface: surface) }
    }

    /// `dropFaces(of:)`: the surfaces that read as chat `run` are the map's own, so a failed hand-off (rare) says all.
    func dropFacesNaming(of run: String) {
        dropFaces(of: run)
        WorkspaceRowChanges.shared.changedAll("TerminalChatTabs.dropFaces")
    }
}
