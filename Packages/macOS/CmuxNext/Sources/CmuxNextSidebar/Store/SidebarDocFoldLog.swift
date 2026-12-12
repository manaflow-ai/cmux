/// The groups each of a sidebar document's last fold-only batches folded (id to `collapsed`), oldest first. A window
/// follows the folds through an observation of `SidebarDocStore.foldRevision`, which wakes it once for a burst of
/// batches (Collapse All and Collapse Others answer one batch per group in one turn), so it reads here every batch
/// it has not applied (`since(_:at:)`), not the last alone.
nonisolated struct SidebarDocFoldLog: Sendable {
    /// How many batches are kept; a reader further behind takes every confirmed fold as one batch instead.
    static let limit = 64
    private var batches: [[String: Bool]] = []

    init() {}

    /// Keeps `batch` as the newest.
    mutating func append(_ batch: [String: Bool]) {
        batches.append(batch)
        if batches.count > Self.limit { batches.removeFirst(batches.count - Self.limit) }
    }

    /// The batches after fold revision `seen`, in the order they came, when the newest kept is revision `revision`
    /// (the store's fold revision now: it moves by one per batch). Nil when that many are no longer kept.
    func since(_ seen: UInt64, at revision: UInt64) -> [[String: Bool]]? {
        let missed = revision &- seen
        return missed <= UInt64(batches.count) ? Array(batches.suffix(Int(missed))) : nil
    }
}
