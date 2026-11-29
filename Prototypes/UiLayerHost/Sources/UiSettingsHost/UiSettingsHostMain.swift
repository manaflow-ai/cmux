import AppKit
import CmuxNextSettingsWindow
import Foundation
import UiShellShootKit

// The UI shell's CmuxNextSettingsWindow host: `cmux-ui-settings --shoot DIR [--scene density-overlay]`. It links the
// Settings window module and what it needs (CmuxNextUiSettingsModules), not the app composition root, so a Settings
// window change rebuilds that module and this host's link; the leaf shell (cmux-ui-layer) never waits on it.

@main
@MainActor
struct UiSettingsHostMain {
    static func main() {
        UiShellShooter.runIfAsked { _ in scenes() }
        let usage = "usage: cmux-ui-settings --shoot DIR [--scene S] [--variant V] [--appearance light,dark] | --list\n"
        FileHandle.standardError.write(Data(usage.utf8))
        exit(64)
    }

    static func scenes() -> [UiShellScene] {
        // `keeping:` holds the playground for the shot and opens a new one per shot (the shooter draws only windows a
        // scene opens). An unlabeled multi-statement closure matched both `open:` and `keeping:` (ui shells build run
        // 46298684086).
        [UiShellScene(name: "density-overlay", module: "CmuxNextSettingsWindow", keeping: {
            let playground = DensityOverlayPlaygroundWindow()
            playground.show()
            return [playground]
        })]
    }
}
