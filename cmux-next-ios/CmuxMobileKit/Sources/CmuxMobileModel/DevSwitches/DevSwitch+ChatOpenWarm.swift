import Foundation

extension DevSwitch {
    /// What the app makes ready after launch so the first chat opened does not pay for it on the
    /// main thread, in the frame that starts the push (CmuxMobileAgentChat `ChatOpenWarmUp`).
    /// `symbols`: the SF Symbols chat rows drew last time, looked up off the main thread.
    /// `types`: that, and the Swift runtime's first use of the chat page's view types, off the
    /// main thread. `page`: that, and one chat page built off screen on the main thread while the
    /// app rests (never drawn, never while a finger scrolls). `screen`: that, and one workspace
    /// screen (its tabs, bar, a chat page and its composer, on data of its own) built the same way,
    /// and every main-thread step only once the Workspaces list has shown and the main thread has
    /// been idle for three quarters of a second. Read once a launch.
    public static let chatOpenWarm = DevSwitch("chat.openWarm", title: "Chat Open Warm-Up", default: "off", [
        "off": "Nothing: the first open pays",
        "symbols": "Row symbols, off the main thread",
        "types": "Symbols and view types, off the main thread",
        "page": "Those, and one page built off screen at rest",
        "screen": "Those, and a workspace screen, once the list rests",
    ])
}
