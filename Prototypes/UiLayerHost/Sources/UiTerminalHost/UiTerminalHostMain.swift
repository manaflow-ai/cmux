import AppKit
import Foundation
import UiShellShootKit
import UiTerminalScenes

// The UI shell's CmuxNextTerminal host: `cmux-ui-terminal --shoot DIR [--scene terminal-chrome]`.

@main
@MainActor
struct UiTerminalHostMain {
    static func main() {
        UiShellShooter.runIfAsked { _ in scenes() }
        let usage = "usage: cmux-ui-terminal --shoot DIR [--scene terminal-chrome] [--appearance light,dark] | --list\n"
        FileHandle.standardError.write(Data(usage.utf8))
        exit(64)
    }

    static func scenes() -> [UiShellScene] { UiTerminalScenes.all() }
}
