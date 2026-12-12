import AppKit
import CmuxNextActions
import Foundation
import UiShellShootKit

// CmuxNextActions's scenes as a library: the host (UiActionsHost) shoots them and the gallery (cmux-ui-gallery, UiGallery) browses
// them, so both draw the same windows. Names stay literal `UiShellScene(name: "...")`:
// scripts/cmux-next/check-ui-shell-scenes.py reads them.
@MainActor
public enum UiActionsScenes {
    /// What the menu bar scene's windows need alive until the shot.
    public static var kept: [AnyObject] = []
    public static func all() -> [UiShellScene] {
        #if DEBUG
        [UiShellScene(name: "action-menus", module: "CmuxNextActions", keeping: ActionsUiScene.show),
         UiShellScene(name: "menu-bar", module: "CmuxNextActions", variants: MenuBarUiScene.variants) { variant in
             kept += MenuBarUiScene.show(variant: variant)
         }]
        #else
        []
        #endif
    }
}
