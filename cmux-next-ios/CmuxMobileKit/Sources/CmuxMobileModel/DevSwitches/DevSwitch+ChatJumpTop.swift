import Foundation

extension DevSwitch {
    /// How the agent chat's Jump to top (the control, and a tap on the status bar) reaches the
    /// chat's first turn when older turns are not in the list. `pages`: the list goes on through
    /// each older page, one after another. `swap`: the chat's first page is read ahead and kept,
    /// and the jump is one bounded motion that puts it on screen (`ChatKeyboardDock`). The steady
    /// list only (`chat.list`).
    public static let chatJumpTop = DevSwitch("chat.jumpTop", title: "Chat Jump to Top", default: "pages", [
        "pages": "Through each older page",
        "swap": "One motion onto the first page, kept ready",
        "fade": "The rows left dissolve as the first page settles in",
        "cut": "Cut onto the first page, settling in",
    ])
}
