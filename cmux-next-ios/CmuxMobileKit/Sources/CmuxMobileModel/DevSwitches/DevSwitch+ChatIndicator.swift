import Foundation

extension DevSwitch {
    /// What the chat transcript's scroll indicator shows its place in. The list holds a window of
    /// the chat's turns (the rest are on this phone's disk or still on the Mac). `pages`: the
    /// system's indicator on the list as long as the turns it holds, so it shows the place in
    /// those. `length`: the list is as long as the whole chat (its layout keeps room for the
    /// turns it does not hold, and the page under the screen comes in when the screen reaches
    /// it), so the system's indicator is at the place in the whole chat and a finger drags it
    /// through all of it (`ChatListLength`). The steady list only (`chat.list`).
    public static let chatIndicator = DevSwitch("chat.indicator", title: "Chat Scroll Indicator", default: "pages", [
        "pages": "The system's: the place in the turns held",
        "length": "The system's, on a list as long as the whole chat",
    ])
}
