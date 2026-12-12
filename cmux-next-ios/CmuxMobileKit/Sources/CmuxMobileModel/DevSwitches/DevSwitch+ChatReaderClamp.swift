import Foundation

extension DevSwitch {
    /// The content height the chat keeps a reader's offset inside while they do not follow the
    /// newest row. `heard`: the height of the transcript's last layout pass, which is the old one
    /// between a reload that put rows in above the reader and that pass. `live`: never less than
    /// the list's height with every change so far. Read at each layout pass.
    public static let chatReaderClamp = DevSwitch("chat.readerClamp", title: "Chat Reader's Range After Rows Go In", default: "heard", [
        "heard": "The last layout pass's height", "live": "The list's height now",
    ])
}
