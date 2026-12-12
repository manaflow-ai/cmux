import Foundation

extension DevSwitch {
    /// A finished turn's edited-files card needs the turn's line diff, which is made off the main
    /// thread. `late` (today): the turn's rows go in without the card, and the card goes in when
    /// the diff lands, pushing the rows around it apart (106 pt at 0.3 s after a chat opens, the
    /// shift recorder 2026-12-11). `reserved`: the card is there from the turn's first frame, with
    /// its files (their number, names and so the card's height need no diff); the line counts are
    /// drawn in place when the diff lands.
    public static let chatEditedCard = DevSwitch("chat.editedCard", title: "Chat Edited-Files Card", default: "late", [
        "late": "Goes in when its diff is ready", "reserved": "In place from the first frame",
    ])
}
