import Foundation

extension DevSwitch {
    /// Who draws the text of the running answer's last block while it streams, where labels show
    /// pictures (`chat.rowText` at `picture`) and the block is laid out off the main thread
    /// (`chat.streamTail` at `ahead`): the label, the whole block on the main thread at each reveal,
    /// or the task that lays the block out, which hands the picture over. Read once a launch.
    public static let chatTailPicture = DevSwitch("chat.tailPicture", title: "Streaming Block's Text", default: "spot", [
        "spot": "Drawn by its label at each reveal (the main thread, the whole block)", "ahead": "Drawn with its layout, off the main thread (next launch)",
    ])
}
