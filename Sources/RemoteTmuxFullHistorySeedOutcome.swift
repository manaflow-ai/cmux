import Foundation

/// How loading a mirrored pane's full tmux history ended.
enum RemoteTmuxFullHistorySeedOutcome: Equatable, Sendable {
    /// The surface was repainted with `historyRows` rows of history. `truncated` when
    /// some older history may be missing: tmux held more than one load reads, the seed
    /// dropped its oldest rows to stay within its byte budget, or rows scrolled into
    /// history faster than the oldest capture left room for.
    case loaded(historyRows: Int, truncated: Bool)
    /// The pane shows a full-screen app on the alternate screen, which has no history.
    case alternateScreen
    /// The query or capture failed, or the stream reset first.
    case failed
}
