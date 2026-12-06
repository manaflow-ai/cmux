import AppKit
import CmuxNextUpdater
import Foundation
import UiShellShootKit

// The UI shell's CmuxNextUpdater host: `cmux-ui-updater --shoot DIR [--scene update-sheet] [--variant V]`. It links
// the Updater module (CmuxNextUiUpdaterModules), not the app composition root, so an Updater change rebuilds that
// module and this host's link; the leaf shell (cmux-ui-layer) never waits on it.

@main
@MainActor
struct UiUpdaterHostMain {
    /// The presented sheet per shot, kept alive until the process exits.
    static var kept: [AnyObject] = []

    static func main() {
        UiShellShooter.runIfAsked { _ in scenes() }
        let usage = "usage: cmux-ui-updater --shoot DIR [--scene S] [--variant V] [--appearance light,dark] | --list\n"
        FileHandle.standardError.write(Data(usage.utf8))
        exit(64)
    }

    static func scenes() -> [UiShellScene] {
        #if DEBUG
        [UiShellScene(name: "update-sheet", module: "CmuxNextUpdater", variants: UpdaterUiScene.variants) { variant in
            kept += UpdaterUiScene.show(variant)
        }]
        #else
        []
        #endif
    }
}
