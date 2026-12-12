import Foundation

extension DevSwitch {
    /// Which row the chat's list keeps in place when every row is laid out again (a new text size,
    /// a new width). `none`: the row at the reader's offset once the old heights are forgotten,
    /// which is not the row they read when rows above it were laid out off their estimates.
    /// `reader`: the reader's first row as it was on screen before the change. Read at each change.
    public static let chatRelayoutHold = DevSwitch("chat.relayoutHold", title: "Chat Row Held Through a New Text Size", default: "none", [
        "none": "The row at the offset after the change", "reader": "The reader's first row before the change",
    ])
}
