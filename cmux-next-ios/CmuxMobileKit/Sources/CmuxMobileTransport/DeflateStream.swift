/// One deflate stream over a `daemon` channel's lines (PROTOCOL.md "Terminal output on the
/// link", cmux-mobile-link `stream_deflate.rs`). A terminal's output crosses the link as JSON
/// lines with the PTY bytes in base64, 1.34 times what the terminal wrote; as one deflate
/// stream a redraw is coded against the redraw before it and costs a third to a fifth.
///
/// The phone asks when it opens the channel, and only a Mac whose host lists ``capability``:
/// the link inflates the stream below Swift (cmux-mobile-link-ffi `ChannelHandle.recv`), so
/// the channel reads as the same lines either way.
public enum DeflateStream {
    /// The Mac host's `version` capability.
    public static let capability = "daemon-deflate-stream-v1"
    /// The channel args that ask a host for the stream.
    public static let channelArgs = ["compression": "deflate-stream"]

    /// The args to open a terminal's `daemon` channel with on a Mac that listed
    /// `macCapabilities` (nil: not heard yet).
    public static func args(macCapabilities: Set<String>?) -> [String: String] {
        macCapabilities?.contains(capability) == true ? channelArgs : [:]
    }
}
