/// Reads the tree again when a command failed because the daemon no longer has what it named.
/// Without it an SSH machine's workspace whose last shell exited stayed with a dead tab: Close
/// answered "already closed" and changed nothing, and each Restart failed on its unknown tab
/// (feedback ssh-last-exit, 2026-12-21).
///
/// One per connection (`StoreDriver.goneTargets`), so a new connection asks afresh. Through
/// `refresh()`: a snapshot already in flight may predate the close, so one more is read after it,
/// and no other wait sees a failed resync. Once per applied event of the connection: a tab that
/// the tree still lists after that read is refused for another cause (a runtime the daemon lost),
/// and asking again on each refusal would read the whole tree forever. A disconnected store reads
/// it on its next connect.
@MainActor public final class GoneTargetResync {
    /// The store's last applied event when a gone-target refusal last asked for the tree.
    private var askedAt: UInt64?

    nonisolated init() {}

    /// Whether `error` is the daemon saying the workspace, screen, pane or tab a command named is
    /// gone (`unknown surface 14`, `unknown tab 14`, `unknown workspace ws_...`): when this mirror
    /// still lists it, the mirror is behind the daemon.
    public nonisolated static func names(_ error: any Error) -> Bool {
        guard case let DaemonError.command(_, message, code, _, _) = error, code == nil else { return false }
        return prefixes.contains { message.hasPrefix($0) }
    }

    private nonisolated static let prefixes = ["unknown surface", "unknown workspace", "unknown screen",
                                               "unknown pane", "unknown tab"]

    /// Returns whether `error` names a gone target; when it does and `store` is connected, the tree
    /// is read again, at most once per applied event.
    @discardableResult
    public static func note(_ error: any Error, in store: DaemonStore) -> Bool {
        guard names(error) else { return false }
        guard let resync = store.driver?.goneTargets, resync.askedAt != store.appliedSequence else { return true }
        resync.askedAt = store.appliedSequence
        // task-owner: one refresh per gone-target point (askedAt); refresh returns when the driver ends
        Task { await store.refresh() }
        return true
    }
}
