import Foundation

extension DevSwitch {
    /// How a terminal tab enters Tap Mode (the keyboard never comes up), a prototype of five
    /// ways side by side (`TapModeEntry` in CmuxMobileTerminal reads it). The page menu's Turn On
    /// Tap Mode row stays in all of them.
    public static let terminalTapModeEntry = DevSwitch("terminal.tapModeEntry", title: "Tap Mode Entry", default: "handKey", [
        "handKey": "Hand key in the key row",
        "twoFingers": "Two-finger tap on the terminal",
        "hideKey": "Hiding the keyboard enters it",
        "longPress": "Long press on the keyboard key",
        "menuOnly": "Page menu only",
    ])
}
