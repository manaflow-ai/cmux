import Foundation

extension DevSwitch {
    /// With `chat.openLand` at `resting`, a chat whose history is on its way draws its composer as
    /// it rests under turns (collapsed). `rest` (today): every such chat, so one that turns out to
    /// have no turn shows the collapsed composer for 130 to 171 ms before its own (the open runs,
    /// 2026-12-11). `known`: a chat the Mac lists with no turn (its row's `turnCount` is 0, no
    /// prompt, no last turn) draws its own composer from the first frame. A row that does not say
    /// (an older Mac) rests as today.
    public static let chatOpenEmpty = DevSwitch("chat.openEmpty", title: "Empty Chat's Composer on Open", default: "rest", [
        "rest": "Collapsed until its history is read", "known": "Its own when the Mac lists no turn",
    ])
}
