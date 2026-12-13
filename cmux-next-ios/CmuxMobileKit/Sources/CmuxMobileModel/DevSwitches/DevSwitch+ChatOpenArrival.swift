import Foundation

extension DevSwitch {
    /// A turn that begins in the half second after a chat's rows were placed (the open window, in
    /// which a following chat lands on its newest row at once while its rows are measured into
    /// place). `land` (today): the turn's first rows move the rows already drawn above them at once
    /// (134 pt in one frame, the shift recorder 2026-12-11). `rise`: the chat rises to them on the
    /// follow's own motion, as it does for a turn that begins any later.
    public static let chatOpenArrival = DevSwitch("chat.openArrival", title: "Turn Begins as Chat Opens", default: "land", [
        "land": "Its rows land at once", "rise": "The chat rises to them",
    ])
}
