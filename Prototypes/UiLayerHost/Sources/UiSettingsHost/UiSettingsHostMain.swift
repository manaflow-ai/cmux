import AppKit
import UiSettingsScenes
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

    static func scenes() -> [UiShellScene] { UiSettingsScenes.all() }
}
