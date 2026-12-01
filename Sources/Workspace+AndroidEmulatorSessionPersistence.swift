import Bonsplit
import CmuxWorkspaces
import Foundation

struct SessionAndroidEmulatorPanelSnapshot: Codable, Sendable {
    var avdID: String?
}

extension Workspace {
    func androidEmulatorSessionSnapshot(for panel: any Panel) -> SessionAndroidEmulatorPanelSnapshot? {
        guard let androidPanel = panel as? AndroidEmulatorPanel else { return nil }
        return SessionAndroidEmulatorPanelSnapshot(avdID: androidPanel.avdID)
    }

    /// Restores the pane without booting a VM behind the user's back: it re-attaches when the
    /// AVD is already running and otherwise shows the picker with the AVD preselected.
    func restoreAndroidEmulatorPanel(
        from snapshot: SessionPanelSnapshot,
        inPane paneId: PaneID
    ) -> UUID? {
        let panel = AndroidEmulatorPanel(avdID: snapshot.androidEmulator?.avdID, bootIfNeeded: false)
        guard let restored = insertAndroidEmulatorPanel(panel, inPane: paneId, focus: false, targetIndex: nil) else {
            return nil
        }
        applySessionPanelMetadata(snapshot, toPanelId: restored.id)
        return restored.id
    }
}
