/// `history.closed.maxGroups` and `history.closed.maxAgeDays` applied to one
/// daemon's closed history (reopen-closed.md S1b). The daemon stores no
/// limit: the app compares its mirror with the limits and, when the history
/// is over one, sends `closed.delete {all, keep_newest, before_ms}`. What to
/// delete is cmux-window-rules `closed_retention::plan` (`ClosedHistoryRetention`).
public struct ClosedRetention: Sendable, Equatable {
    /// Groups to keep; 0 keeps every group.
    public var maxGroups: Int
    /// Days to keep a group; 0 keeps groups of any age.
    public var maxAgeDays: Int

    public init(maxGroups: Int, maxAgeDays: Int) {
        self.maxGroups = maxGroups
        self.maxAgeDays = maxAgeDays
    }

    /// What one `closed.delete` deletes: groups closed before `beforeMs`,
    /// and every group but the newest `keepNewest`.
    public struct Prune: Sendable, Equatable, Decodable {
        public var beforeMs: UInt64?
        public var keepNewest: Int?
    }
}

extension StateResourceClient {
    /// Applies a retention prune (`closed.delete {all, before_ms, keep_newest}`).
    public func pruneClosed(_ prune: ClosedRetention.Prune) async throws {
        var params: [String: JSONValue] = ["all": .bool(true)]
        if let beforeMs = prune.beforeMs { params["before_ms"] = .string(String(beforeMs)) }
        if let keepNewest = prune.keepNewest { params["keep_newest"] = .number(Double(keepNewest)) }
        try await stateMutation("closed.delete", params)
    }
}
