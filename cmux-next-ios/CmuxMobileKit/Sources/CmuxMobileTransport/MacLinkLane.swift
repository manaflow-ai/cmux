/// Lanes a channel asks for through its open args (PROTOCOL.md "Lanes").
public enum MacLinkLane {
    /// Args for a terminal's attach `daemon` channel: the link opens it on the `terminal` lane,
    /// a stream of its own, when the Mac and the carrier have one, and on the main stream
    /// otherwise (cmux-mobile-link-ffi `terminal_lane`). The key never reaches the Mac.
    public static let terminalArgs = ["lane": "terminal"]
}
