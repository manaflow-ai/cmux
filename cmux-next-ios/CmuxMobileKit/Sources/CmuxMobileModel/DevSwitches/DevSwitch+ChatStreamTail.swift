import Foundation

extension DevSwitch {
    /// The running answer's last block as it grows: built and measured whole on the main thread at
    /// every reveal (`now`), or, once it is long (`ChatTranscriptList.tailAheadBytes`), off the
    /// main thread, its row one reveal behind the stream (`ahead`).
    public static let chatStreamTail = DevSwitch("chat.streamTail", title: "Chat Streaming Block Layout", default: "now", [
        "now": "On the main thread at every reveal", "ahead": "Off the main thread once the block is long",
    ])
}
