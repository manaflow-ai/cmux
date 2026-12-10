import AppKit
import CmuxNextMacScreen
import Foundation
import UiShellShootKit

// CmuxNextMacScreen's scenes as a library: the host (UiScreenHost) shoots them and the gallery (cmux-ui-gallery, UiGallery) browses
// them, so both draw the same windows. Names stay literal `UiShellScene(name: "...")`:
// scripts/cmux-next/check-ui-shell-scenes.py reads them.
@MainActor
public enum UiScreenScenes {
    public static func all() -> [UiShellScene] {
        #if DEBUG
        [UiShellScene(name: "mac-screen-home", module: "CmuxNextMacScreen", keeping: MacScreenUiScene.show)]
        #else
        []
        #endif
    }
}
