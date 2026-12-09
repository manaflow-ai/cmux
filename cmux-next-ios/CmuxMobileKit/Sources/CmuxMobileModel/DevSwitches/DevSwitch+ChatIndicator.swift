import Foundation

extension DevSwitch {
    /// What the chat transcript's scroll indicator shows its place in. The list holds a window of
    /// the chat's turns (the rest are on this phone's disk or still on the Mac). `app`: cmux draws
    /// the indicator, at the place in the whole chat, and a finger on it goes through all of it;
    /// the list keeps its turns and its length (`ListScrollKnob`, as the Workspaces list's).
    /// `length`: the list is as long as the whole chat (its layout keeps room for the turns it
    /// does not hold, and the page under the screen comes in when the screen reaches it), so the
    /// system's indicator is at the place in the whole chat and a finger drags it through all of
    /// it (`ChatListLength`). `pages`: the system's indicator on the list as long as the turns it
    /// holds, so it shows the place in those. `app` and `length` are the steady list's
    /// (`chat.list`); the classic list has the system's on the turns it holds. Every build's
    /// default is `app` (`ChatIndicatorMode.standard`); cmux INTERNAL chooses among the three in
    /// Settings > Internal.
    public static let chatIndicator = DevSwitch("chat.indicator", title: "Chat Scroll Indicator", default: "app", [
        "app": "Drawn by cmux: the place in the whole chat (steady list)",
        "scrub": "Drawn by cmux: a label while dragging, the list goes to the place when the finger rests",
        "length": "The system's, on a list as long as the whole chat (steady list)",
        "pages": "The system's: the place in the turns held",
    ])
}
