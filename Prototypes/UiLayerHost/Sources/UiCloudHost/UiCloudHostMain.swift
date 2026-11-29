import AppKit
import CmuxNextCloudUI
import Foundation
import UiShellShootKit

// The UI shell's CmuxNextCloudUI host: `cmux-ui-cloud --shoot DIR [--scene env-secrets]`. It links Cloud UI and what
// it needs (CmuxNextUiCloudModules), not the app composition root, so a Cloud UI change rebuilds that module and this
// host's link; the leaf shell (cmux-ui-layer) never waits on it.

@main
@MainActor
struct UiCloudHostMain {
    static func main() {
        UiShellShooter.runIfAsked { _ in scenes() }
        let usage = "usage: cmux-ui-cloud --shoot DIR [--scene S] [--variant V] [--appearance light,dark] | --list\n"
        FileHandle.standardError.write(Data(usage.utf8))
        exit(64)
    }

    static func scenes() -> [UiShellScene] {
        #if DEBUG
        // `keeping:` holds the playground's owner until the shot is done (it draws after `open` returns).
        [UiShellScene(name: "env-secrets", module: "CmuxNextCloudUI", keeping: openEnvSecrets)]
        #else
        []
        #endif
    }

    #if DEBUG
    static func openEnvSecrets() -> [AnyObject] {
        let playground = EnvSecretsPlayground()
        playground.show(direction: 1, state: 2, dark: true)
        return [playground]
    }
    #endif
}
