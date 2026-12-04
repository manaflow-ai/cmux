/// The layout strings and zoom flag tmux announced for one window, compared as sent.
///
/// tmux announces a `%layout-change` for every window of the session after any
/// `refresh-client -C`, even a size claim for one other window, and most of those
/// announcements repeat the layout the window already has. Two equal keys describe
/// the same pane geometry, so a window whose tree came from one key needs no rects
/// fetch when the same key is announced again (see
/// ``RemoteTmuxRectsQueryPlanner/isRepeat(_:windowId:hasTree:)``).
///
/// ```swift
/// let key = RemoteTmuxRawLayoutKey(
///     layout: "b25d,80x24,0,0,1", visibleLayout: "b25d,80x24,0,0,1", zoomed: false
/// )
/// ```
public struct RemoteTmuxRawLayoutKey: Equatable, Sendable {
    /// The `#{window_layout}` string exactly as tmux sent it.
    public var layout: String
    /// The `#{window_visible_layout}` string as tmux sent it, or empty when the
    /// announcement carried none.
    public var visibleLayout: String
    /// Whether the window was zoomed with a parseable visible layout.
    public var zoomed: Bool

    /// Creates a key from the raw strings of one layout announcement.
    ///
    /// - Parameter layout: The `#{window_layout}` string as sent.
    /// - Parameter visibleLayout: The `#{window_visible_layout}` string as sent, or
    ///   empty when the announcement carried none.
    /// - Parameter zoomed: Whether the window is zoomed with a parseable visible layout.
    public init(layout: String, visibleLayout: String, zoomed: Bool) {
        self.layout = layout
        self.visibleLayout = visibleLayout
        self.zoomed = zoomed
    }
}
