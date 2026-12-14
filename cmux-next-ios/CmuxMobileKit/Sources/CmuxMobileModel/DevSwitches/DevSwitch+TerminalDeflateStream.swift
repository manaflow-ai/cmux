import Foundation

extension DevSwitch {
    /// A terminal's output as one deflate stream (`daemon-deflate-stream-v1`): "auto" asks a Mac that lists it,
    /// "off" opens the terminal's channel as before, so the same phone and Mac can be compared with and
    /// without it (`cmux device traffic` on the Mac counts the terminal's bytes). Applies to terminals opened after.
    public static let terminalDeflateStream = DevSwitch("terminal.deflateStream", title: "Terminal Output Compression", default: "auto", [
        "auto": "Ask the Mac for it", "off": "Off (compare without it)",
    ])
}
