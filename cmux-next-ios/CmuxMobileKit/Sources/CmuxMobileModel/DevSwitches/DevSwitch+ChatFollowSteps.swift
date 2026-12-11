import Foundation

extension DevSwitch {
    /// How a chat that follows its newest row moves while a turn streams. `today`: rows that give
    /// room back (the working line swapped for a tool's line or for the answer's first line) make
    /// the content shorter and the page comes down by that much in the swap's frame; and the
    /// follow's rise draws a late frame's whole time in the next one. `floor`: the content's end
    /// holds while the turn streams (the room stays under the last row and growth fills it first).
    /// `frame`: the rise moves one display frame's step a frame. `even`: both.
    public static let chatFollowSteps = DevSwitch("chat.followSteps", title: "Chat Follow While a Turn Streams", default: "today", [
        "today": "The page comes down with shorter rows", "floor": "The content's end holds",
        "frame": "One frame's rise a frame", "even": "The end holds, one frame's rise a frame",
    ])
}
