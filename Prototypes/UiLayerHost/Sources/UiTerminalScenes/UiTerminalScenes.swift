import AppKit
import CmuxNextTerminal
import UiShellShootKit

// CmuxNextTerminal's scene as a library: the host and the gallery use the same deterministic terminal fixture.
@MainActor
public enum UiTerminalScenes {
    public static func all() -> [UiShellScene] {
        #if DEBUG
        [UiShellScene(name: "terminal-chrome", module: "CmuxNextTerminal", keeping: TerminalUiScene.show)]
        #else
        []
        #endif
    }
}
