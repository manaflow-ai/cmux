import AppKit
import CmuxNextCloudUI
import Foundation
import UiShellShootKit

// CmuxNextCloudUI's scenes as a library: the host (UiCloudHost) shoots them and the gallery (cmux-ui-gallery, UiGallery) browses
// them, so both draw the same windows. Names stay literal `UiShellScene(name: "...")`:
// scripts/cmux-next/check-ui-shell-scenes.py reads them.
@MainActor
public enum UiCloudScenes {
    public static func all() -> [UiShellScene] {
        #if DEBUG
        // `keeping:` holds the playground for the shot and opens a new one per shot, as the Settings host does.
        [UiShellScene(name: "env-secrets", module: "CmuxNextCloudUI", keeping: {
            let playground = EnvSecretsPlayground()
            playground.show(direction: 1, state: 2, dark: true)
            return [playground]
        })]
        #else
        []
        #endif
    }
}
