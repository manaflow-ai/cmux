import Foundation

extension DevSwitch {
    /// When a turn ends with the reader far above its answer: the rows the stream left unmeasured
    /// (`ChatTranscriptList.streamsOffScreen`) are all laid out in that reload on the main thread
    /// (`now`), or off the main thread, taking their heights as they land (`ahead`).
    public static let chatStreamEnd = DevSwitch("chat.streamEnd", title: "Chat Turn End, Reader Above", default: "now", [
        "now": "Lay the answer's rows out at once", "ahead": "Lay them out off the main thread",
    ])
}
