import Foundation

extension DevSwitch {
    /// Whether the chat page a workspace screen showed is kept when the screen is popped
    /// (CmuxMobileAgentChat `ChatReopenKeep`). `off`: today's: the page's controller, its list and
    /// its cells go with the screen, and opening the same chat again builds them again (the frame
    /// after the push starts: 27 to 31 ms of main-thread CPU on a reopen, the open bench
    /// 2026-12-11). `one`: the one chat page that was on screen is kept, off every screen and
    /// doing no work, and the same chat opened again takes it back as it is. It is let go on a
    /// memory warning, a minute after the pop, and when another workspace opens. Read once a launch.
    public static let chatReopenKeep = DevSwitch("chat.reopenKeep", title: "Chat Page After Back", default: "off", [
        "off": "Freed with the screen",
        "one": "The last one kept for a minute",
    ])
}
