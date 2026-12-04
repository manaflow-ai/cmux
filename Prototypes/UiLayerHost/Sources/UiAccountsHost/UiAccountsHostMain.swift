import AppKit
import CmuxNextAccounts
import Foundation
import SwiftUI
import UiShellShootKit

// The UI shell's CmuxNextAccounts host: `cmux-ui-accounts --shoot DIR [--scene accounts-section]`. It links the
// Accounts module and what it needs (CmuxNextUiAccountsModules), not the app composition root, so an Accounts change
// rebuilds that module and this host's link; the leaf shell (cmux-ui-layer) never waits on it.

@main
@MainActor
struct UiAccountsHostMain {
    static func main() {
        UiShellShooter.runIfAsked { _ in scenes() }
        let usage = "usage: cmux-ui-accounts --shoot DIR [--scene S] [--variant V] [--appearance light,dark] | --list\n"
        FileHandle.standardError.write(Data(usage.utf8))
        exit(64)
    }

    static func scenes() -> [UiShellScene] {
        #if DEBUG
        [UiShellScene(name: "accounts-section", module: "CmuxNextAccounts", keeping: {
            AccountsUiScene.show { model in
                let root = AccountsSectionView(model: model, palette: .app)
                    .padding(20)
                    .frame(width: 560)
                return NSHostingView(rootView: root)
            }
        })]
        #else
        []
        #endif
    }
}
