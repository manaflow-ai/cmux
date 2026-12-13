import AppKit
import CmuxNextPalette
import UiShellShootKit

@MainActor
public enum UiPaletteScenes {
    public static func all() -> [UiShellScene] {
        #if DEBUG
        [UiShellScene(name: "palette-commands", module: "CmuxNextPalette", keeping: PaletteUiScene.show)]
        #else
        []
        #endif
    }
}
