import AppKit
import CmuxNextAccounts
import Foundation
import UiShellShootKit

// CmuxNextAccounts's scenes as a library: the host (UiAccountsHost) shoots them and the gallery (cmux-ui-gallery, UiGallery) browses
// them, so both draw the same windows. Names stay literal `UiShellScene(name: "...")`:
// scripts/cmux-next/check-ui-shell-scenes.py reads them.
@MainActor
public enum UiAccountsScenes {
    public static func all() -> [UiShellScene] {
        #if DEBUG
        [UiShellScene(name: "accounts-section", module: "CmuxNextAccounts", keeping: AccountsUiScene.show)]
        #else
        []
        #endif
    }
}
