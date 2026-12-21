/// The store's point when a gone-target refusal last asked for the tree: its connection and the
/// last event it applied (`DaemonStore.noteGoneTarget`).
struct GoneTargetMark: Equatable {
    let epoch: Int
    let sequence: UInt64
}

extension DaemonStore {
    /// Whether `error` is the daemon saying the workspace, screen, pane or tab a command named
    /// is gone (`unknown surface 14`, `unknown tab 14`, `unknown workspace ws_...`): when this
    /// mirror still lists it, the mirror is behind the daemon.
    public nonisolated static func namesGoneTarget(_ error: any Error) -> Bool {
        guard case let DaemonError.command(_, message, code, _, _) = error, code == nil else { return false }
        return goneTargetPrefixes.contains { message.hasPrefix($0) }
    }

    private nonisolated static let goneTargetPrefixes = ["unknown surface", "unknown workspace", "unknown screen",
                                                         "unknown pane", "unknown tab"]

    /// A command failed because the daemon no longer has what it named (`namesGoneTarget`): the
    /// tree is read again, so what the daemon closed while this mirror missed it goes. Without it
    /// an SSH machine's workspace whose last shell exited stayed with a dead tab: Close answered
    /// "already closed" and changed nothing, and each Restart failed on its unknown tab
    /// (feedback ssh-last-exit, 2026-12-21).
    ///
    /// Through `refresh()`: a snapshot already in flight may predate the close, so one more is
    /// read after it, and no other wait sees a failed resync. Once per point of the store (its
    /// connection and last applied event): a tab that the tree still lists after that read is
    /// refused for another cause (a runtime the daemon lost), and asking again on each refusal
    /// would read the whole tree forever. A disconnected store reads it on its next connect.
    /// Returns whether `error` named a gone target.
    @discardableResult
    public func noteGoneTarget(_ error: any Error) -> Bool {
        guard Self.namesGoneTarget(error) else { return false }
        let mark = GoneTargetMark(epoch: connectionEpoch, sequence: appliedSequence)
        guard driver != nil, goneTargetMark != mark else { return true }
        goneTargetMark = mark
        // task-owner: one refresh per gone-target point (goneTargetMark); refresh returns when the driver ends
        Task { await refresh() }
        return true
    }
}
