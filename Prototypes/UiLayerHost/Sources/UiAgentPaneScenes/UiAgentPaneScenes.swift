import AppKit
import CmuxNextAgentPane
import CmuxNextTabs
import Foundation
import UiShellShootKit

// CmuxNextAgentPane's scenes as a library: the host (UiAgentPaneHost) shoots them and the gallery (cmux-ui-gallery, UiGallery) browses
// them, so both draw the same windows. Names stay literal `UiShellScene(name: "...")`:
// scripts/cmux-next/check-ui-shell-scenes.py reads them.
@MainActor
public enum UiAgentPaneScenes {
    public static func all() -> [UiShellScene] {
        #if DEBUG
        [UiShellScene(name: "agentpane-native", module: "CmuxNextAgentPane", keeping: AgentPaneUiScene.show),
         UiShellScene(name: "agentpane-tabrow-widths", module: "CmuxNextTabs", keeping: PaneTabRowWidthsUiScene.show)]
        #else
        []
        #endif
    }
}
