import CmuxMobileLive
import CmuxTabsKit

/// Live workspace publications wait while a tab zoom runs, and go out in the frame after it
/// (`WorkspaceSync.holdsPublication`, `TabsKitMotion`).
public enum ZoomPublicationHold {
    @MainActor public static func install() {
        WorkspaceSync.holdsPublication = { TabsKitMotion.isMoving }
    }
}
