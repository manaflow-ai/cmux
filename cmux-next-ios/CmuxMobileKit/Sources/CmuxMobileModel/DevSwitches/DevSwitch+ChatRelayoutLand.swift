import Foundation

extension DevSwitch {
    /// A chat that follows its newest row when every row is laid out again (another text size,
    /// width or wrap setting). `rise`: the rows on screen take their new heights with the first one
    /// held, the newest row goes under the composer by what they grew, and the follow rises to it
    /// over a third of a second. `atOnce`: the newest row stays on the composer in that frame.
    public static let chatRelayoutLand = DevSwitch("chat.relayoutLand", title: "Chat Following When Rows Are Laid Out Again", default: "rise", [
        "rise": "Rises to its end on the follow", "atOnce": "Stays on its end in the same frame",
    ])
}
