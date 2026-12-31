import AppKit
import CmuxNextDesign
import CmuxNextSettings
import CmuxNextSettingsWindow
import Foundation
import UiShellShootKit

// CmuxNextSettingsWindow's scenes as a library: the host (UiSettingsHost) shoots them and the gallery (cmux-ui-gallery, UiGallery) browses
// them, so both draw the same windows. Names stay literal `UiShellScene(name: "...")`:
// scripts/cmux-next/check-ui-shell-scenes.py reads them.
@MainActor
public enum UiSettingsScenes {
    public static func all() -> [UiShellScene] {
        // `keeping:` holds the playground for the shot and opens a new one per shot (the shooter draws only windows a
        // scene opens). An unlabeled multi-statement closure matched both `open:` and `keeping:` (ui shells build run
        // 46298684086).
        [
            UiShellScene(name: "density-overlay", module: "CmuxNextSettingsWindow", keeping: {
                let playground = DensityOverlayPlaygroundWindow()
                playground.show()
                return [playground]
            }),
            UiShellScene(name: "settings", module: "CmuxNextSettingsWindow", keeping: {
                let model = DebugSettingsModel(store: .shared, descriptors: DesignTunables.all + SettingsPresentation.tunables)
                let controller = DebugSettingsWindowController(model: model, activeLook: nil)
                controller.present()
                return controller.window.map { [$0] } ?? []
            }),
        ]
    }
}
