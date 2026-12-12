import Foundation

extension DevSwitch {
    /// How a streamed answer's text comes into the agent chat: `smooth` reveals what arrived at an
    /// even pace a moment behind the stream; `off` shows each chunk as it arrives.
    public static let chatPace = DevSwitch("chat.pace", title: "Chat Streaming Pace", default: "smooth", [
        "smooth": "Smooth (even pace)", "off": "Off (as it arrives)",
    ])
}
