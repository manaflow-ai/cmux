extension DaemonStore {
    /// Whether `error` is the daemon saying the workspace, screen, pane or tab a command named
    /// is gone (`unknown surface 14`, `unknown workspace ws_...`): this mirror still listed it,
    /// so the mirror is behind the daemon.
    public nonisolated static func namesGoneTarget(_ error: any Error) -> Bool {
        guard case let DaemonError.command(_, message, code, _, _) = error, code == nil else { return false }
        return goneTargetPrefixes.contains { message.hasPrefix($0) }
    }

    private nonisolated static let goneTargetPrefixes = ["unknown surface", "unknown workspace", "unknown screen",
                                                         "unknown pane", "unknown tab"]

    /// A command failed because the daemon no longer has what it named (`namesGoneTarget`): the
    /// tree is read again, so what the daemon closed while this mirror missed it goes. Without it
    /// an SSH machine's workspace whose last shell exited stayed with a dead tab: Close answered
    /// "already closed" and changed nothing, and each Restart failed with "unknown surface"
    /// (feedback ssh-last-exit, 2026-12-21). One resync at a time; a disconnected store reads
    /// the tree on its next connect anyway. Returns whether `error` named a gone target.
    @discardableResult
    public func noteGoneTarget(_ error: any Error) -> Bool {
        guard Self.namesGoneTarget(error) else { return false }
        guard driver != nil else { return true } // its next connection reads the tree
        // A snapshot already asked for may predate the close: the next event reads it again.
        if isResyncing || resyncRetry != nil { needsResync = true } else { resync() }
        return true
    }
}
