import AppKit
import CmuxCommandPalette
import Foundation

extension CommandPaletteCommandContribution {
    static var newAndroidEmulatorPane: Self {
        Self(
            commandId: "palette.newAndroidEmulatorPane",
            title: { _ in
                String(localized: "command.newAndroidEmulatorPane.title", defaultValue: "New Android Emulator Pane")
            },
            subtitle: { _ in
                String(localized: "command.newAndroidEmulatorPane.subtitle", defaultValue: "Android Virtual Device")
            },
            keywords: ["new", "android", "emulator", "avd", "pixel", "phone", "pane"]
        )
    }
}

extension CommandPaletteHandlerRegistry {
    @MainActor
    mutating func registerNewAndroidEmulatorPane(tabManager: TabManager, windowId: UUID) {
        register(commandId: "palette.newAndroidEmulatorPane") {
            guard let workspace = tabManager.selectedWorkspace,
                  workspace.openAndroidEmulatorBesideFocusedSurface() != nil else {
                NSSound.beep()
                return
            }
        }
    }
}

extension cmuxApp {
    func performNewAndroidEmulatorPaneFromMenu() {
        guard let workspace = activeTabManager.selectedWorkspace,
              workspace.openAndroidEmulatorBesideFocusedSurface() != nil else {
            NSSound.beep()
            return
        }
    }
}
