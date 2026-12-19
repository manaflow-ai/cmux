import Foundation

extension DevSwitch {
    /// The agent chat's transcript drawn by the shared Metal renderer (CmuxMetalTranscript) in place of the UIKit
    /// list, a prototype; the composer stays the native one. Read when a chat opens. `CMUX_METAL_TRANSCRIPT=1` at
    /// launch turns it on too.
    public static let chatMetal = DevSwitch("chat.metal", title: "Chat Metal Transcript", default: "off", [
        "off": "Off (UIKit list)", "on": "On (Metal prototype)",
    ])
}
