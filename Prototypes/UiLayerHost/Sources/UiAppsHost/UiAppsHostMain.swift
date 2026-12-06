import AppKit
import CmuxNextApps
import Foundation
import UiShellShootKit

// The UI shell's CmuxNextApps host: `cmux-ui-apps --shoot DIR [--scene apps-scene]`. It links the Apps module and what
// it needs (CmuxNextUiAppsModules), not the app composition root, so an Apps change rebuilds that module and this
// host's link; the leaf shell (cmux-ui-layer) never waits on it.

@main
@MainActor
struct UiAppsHostMain {
    static func main() {
        UiShellShooter.runIfAsked { _ in scenes() }
        let usage = "usage: cmux-ui-apps --shoot DIR [--scene S] [--variant V] [--appearance light,dark] | --list\n"
        FileHandle.standardError.write(Data(usage.utf8))
        exit(64)
    }

    static func scenes() -> [UiShellScene] {
        #if DEBUG
        [UiShellScene(name: "apps-scene", module: "CmuxNextApps", keeping: AppsUiScene.show)]
        #else
        []
        #endif
    }
}
