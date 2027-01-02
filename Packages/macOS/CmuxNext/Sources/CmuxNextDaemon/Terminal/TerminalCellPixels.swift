/// Ghostty's cell size in backing pixels for a daemon's terminals.
///
/// The cmux-tui daemon starts PTY `TIOCSWINSZ` pixel dimensions (`ws_xpixel`,
/// `ws_ypixel`) and its own Ghostty VT cell metrics (used for `CSI 16t` and
/// Kitty graphics) at an 8x16 fallback until a frontend reports the display's
/// real cell pixel size with `set-cell-pixels`.
public struct TerminalCellPixels: Sendable, Hashable {
    /// One cell's width in backing pixels (clamped to at least 1).
    public var widthPx: Int
    /// One cell's height in backing pixels (clamped to at least 1).
    public var heightPx: Int

    public init(widthPx: Int, heightPx: Int) {
        self.widthPx = max(1, widthPx)
        self.heightPx = max(1, heightPx)
    }
}
