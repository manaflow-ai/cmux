import AppKit
import CmuxNextHomeEngine
import Foundation
import UiShellShootKit

// CmuxNextHomeEngine's scenes as a library: the host (UiHomeHost) shoots them and the gallery (cmux-ui-gallery, UiGallery) browses
// them, so both draw the same windows. Names stay literal `UiShellScene(name: "...")`:
// scripts/cmux-next/check-ui-shell-scenes.py reads them.
@MainActor
public enum UiHomeScenes {
    public static func all() -> [UiShellScene] {
        #if DEBUG
        [UiShellScene(name: "chief-teleport", module: "CmuxNextHomeEngine") { ChiefTeleportPlayground.show() }]
        #else
        []
        #endif
    }
}
