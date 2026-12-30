/// What to do with one pending window when a `list-panes -s` session query ends.
///
/// Returned by ``RemoteTmuxRectsQueryPlanner/sessionReplyStep(windowId:inReply:windowQueryInFlight:)``.
public enum RemoteTmuxSessionRectsReplyStep: Equatable, Sendable {
    /// The session reply carries the window's panes: verify and publish them.
    case publish
    /// The window is missing from the reply (it closed or left the session in the
    /// meantime, or the query failed): send it its own `list-panes -t`, which
    /// retries once and then drops. Never fold it into another session query,
    /// which would miss it again.
    case askAlone
    /// The window is missing from the reply but its own `list-panes -t` is already
    /// on its way; that reply resolves it.
    case wait
}
