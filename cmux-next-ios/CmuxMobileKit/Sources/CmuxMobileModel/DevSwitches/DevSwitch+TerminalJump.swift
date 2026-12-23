import Foundation

extension DevSwitch {
    /// Where the terminal offers Jump to bottom while scrolled up (CmuxMobileTerminal `TerminalJumpStyle`
    /// reads it): five prototypes that take no height from the rows, and the row they replace.
    public static let terminalJump = DevSwitch("terminal.jump", title: "Terminal Jump to Bottom", default: "corner", [
        "row": "Row above the keys (before)", "corner": "1 · Corner button (recommended)", "key": "2 · Key in the key row",
        "tab": "3 · Tab on the dock's edge", "scroller": "4 · Scroll bar end cap", "flick": "5 · Flick down, no button",
    ])
}
