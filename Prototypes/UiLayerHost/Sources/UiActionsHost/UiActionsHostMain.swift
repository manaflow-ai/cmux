import AppKit
import CmuxNextActions
import Foundation
import UiShellShootKit

/// The UI shell's CmuxNextActions host (goal auto-ui-preview-under-60s): `cmux-ui-actions --shoot DIR [--scene
/// action-menus]` draws the menus the action catalog builds (menu bar, a tab's context menu, File) into DIR from an
/// incremental build of the module and what it needs (CmuxNextUiActionsModules), without the app.
@main @MainActor struct UiActionsHostMain {
    static func main() {
        UiShellShooter.runIfAsked { _ in scenes() }
        let usage = "usage: cmux-ui-actions --shoot DIR [--scene S] [--appearance light,dark] | --list\n"
        FileHandle.standardError.write(Data(usage.utf8))
        exit(64)
    }

    static func scenes() -> [UiShellScene] {
        #if DEBUG
        [UiShellScene(name: "action-menus", module: "CmuxNextActions", keeping: ActionsUiScene.show)]
        #else
        []
        #endif
    }
}
