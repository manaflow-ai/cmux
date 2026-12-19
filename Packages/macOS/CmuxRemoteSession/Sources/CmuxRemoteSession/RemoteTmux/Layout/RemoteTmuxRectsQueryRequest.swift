/// The rects queries a ``RemoteTmuxRectsQueryPlanner`` asks the connection to send
/// for the windows it owes.
public enum RemoteTmuxRectsQueryRequest: Equatable, Sendable {
    /// One `list-panes -s` for the whole session. Its reply covers every window
    /// staged before it arrives. Carries the owed window ids, ascending.
    case session([Int])
    /// One `list-panes -t @<id>` per window, in ascending id order.
    case windows([Int])
}
