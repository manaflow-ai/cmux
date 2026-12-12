import Foundation

extension DevSwitch {
    /// A finger's pull past the rows the chat list holds, into the room kept for the turns it does
    /// not hold (`chat.indicator` at `length`), let go there. `snap`: the rows are back at their edge
    /// in the next frame. `glide`: they come back on a spring, as a rubber band lets go
    /// (`ChatTranscriptList.holdFlingAtRows`).
    public static let chatRoomEdge = DevSwitch("chat.roomEdge", title: "Chat Room Edge", default: "snap", [
        "snap": "Snap back in one frame", "glide": "Come back on a spring",
    ])
}
