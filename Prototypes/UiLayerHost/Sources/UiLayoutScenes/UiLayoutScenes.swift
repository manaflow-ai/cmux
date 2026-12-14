import AppKit
import CmuxNextLayout
import Foundation
import UiShellShootKit

// CmuxNextLayout's scenes as a library: the host (UiLayoutHost) shoots them and the gallery (cmux-ui-gallery, UiGallery) browses
// them, so both draw the same windows. Names stay literal `UiShellScene(name: "...")`:
// scripts/cmux-next/check-ui-shell-scenes.py reads them.
@MainActor
public enum UiLayoutScenes {
    public static func all() -> [UiShellScene] {
        #if DEBUG
        [UiShellScene(name: "layout-columns", module: "CmuxNextLayout", keeping: LayoutUiScene.show)]
        #else
        []
        #endif
    }
}
