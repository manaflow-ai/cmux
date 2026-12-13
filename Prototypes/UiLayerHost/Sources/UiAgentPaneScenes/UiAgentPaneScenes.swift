import AppKit
import CmuxNextAgentPane
import CmuxNextRemoteLayerPane
import Foundation
import UiShellShootKit

// CmuxNextAgentPane's and CmuxNextRemoteLayerPane's scenes as a library: the host (UiAgentPaneHost) shoots them and the gallery (cmux-ui-gallery, UiGallery) browses
// them, so both draw the same windows. Names stay literal `UiShellScene(name: "...")`:
// scripts/cmux-next/check-ui-shell-scenes.py reads them.
@MainActor
public enum UiAgentPaneScenes {
    public static func all() -> [UiShellScene] {
        #if DEBUG
        [
            UiShellScene(name: "agentpane-native", module: "CmuxNextAgentPane", keeping: AgentPaneUiScene.show),
            UiShellScene(name: "remote-layer-states", module: "CmuxNextRemoteLayerPane",
                         keeping: { RemoteLayerUiScene.show("remote-layer-states") }),
            UiShellScene(name: "remote-layer-approval", module: "CmuxNextRemoteLayerPane",
                         keeping: { RemoteLayerUiScene.show("remote-layer-approval") }),
        ]
        #else
        []
        #endif
    }
}
