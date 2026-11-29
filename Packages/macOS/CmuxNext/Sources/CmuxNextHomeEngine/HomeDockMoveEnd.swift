public import CmuxNextActions

/// The end of one placement's move out of Home's dock, for a caller that awaits the run's work (`action.run`, the
/// CLI): the run's answer then says the tab is beside Home, not still on its way out of the dock. Without it a script
/// that opened a tab from Home's focused dock and split at once was refused ("The agent chat can't be split"): the
/// split ran before the move had given the new tab the focus (vw4a-ctl-2, HomeFirstOpenTests). Ends when the move
/// lands or fails, or when the creator drops the placement unused (a refused open).
public nonisolated final class HomeDockMoveEnd: Sendable {
    private let continuation: AsyncStream<Never>.Continuation

    /// One for a caller that awaits the run's work (`capturing`), else nil. `track` gets the run's work: a task that
    /// ends with this move.
    @MainActor
    public static func awaited(_ capturing: Bool, track: (ActionWork) -> Void) -> HomeDockMoveEnd? {
        guard capturing else { return nil }
        let (ended, continuation) = AsyncStream<Never>.makeStream()
        // task-owner: one-shot; ends with the move (or the placement's release), never holds the placement.
        track(Task { for await _ in ended {}; return nil })
        return HomeDockMoveEnd(continuation)
    }

    private init(_ continuation: AsyncStream<Never>.Continuation) { self.continuation = continuation }

    public func finish() { continuation.finish() }

    deinit { continuation.finish() }
}
