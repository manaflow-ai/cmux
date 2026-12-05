/// A window's layout exactly as tmux reported it, before `list-panes` corrects the pane rects.
///
/// Two equal values describe the same pane geometry, with one exception the connection tracks
/// itself: a `pane-border-status` change moves pane rows without changing the layout string.
public struct RemoteTmuxRawWindowLayout: Equatable, Sendable {
    /// The full window layout tree.
    public var node: RemoteTmuxLayoutNode
    /// The visible layout tree, which differs from `node` while a pane is zoomed.
    public var visibleNode: RemoteTmuxLayoutNode?
    /// Whether a pane is zoomed.
    public var zoomed: Bool

    public init(node: RemoteTmuxLayoutNode, visibleNode: RemoteTmuxLayoutNode?, zoomed: Bool) {
        self.node = node
        self.visibleNode = visibleNode
        self.zoomed = zoomed
    }
}
