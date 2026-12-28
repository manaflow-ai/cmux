public import Foundation

extension AgentPaneCloudMachines {
    /// The account's move of its cmux Cloud classic VMs to cmux Cloud, as `cloudMachine.list` says it (`classicMove`):
    /// `available` (a move can start), `moving` (one runs) or `moved` (done; `imported` the new machines' ids). The App
    /// sends none when the platform has no move for this account (Move hidden).
    public nonisolated struct ClassicMove: Equatable, Sendable {
        public enum State: String, Sendable { case available, moving, moved }
        public var state: State
        public var count: Int?
        public var imported: [String]
        public init(state: State, count: Int? = nil, imported: [String] = []) {
            (self.state, self.count, self.imported) = (state, count, imported)
        }

        var reply: [String: Any] {
            var value: [String: Any] = ["state": state.rawValue]
            if let count, count >= 0 { value["count"] = count }
            if !imported.isEmpty { value["imported"] = imported }
            return value
        }
    }

    /// One classic VM's word on the move (`cloud.migration.status` per VM): whether it may move, and why not
    /// (`plan.required`: only a paid plan moves). The row carries `moveEligible` and `moveBlocked`.
    public nonisolated struct ClassicMoveRow: Equatable, Sendable {
        public var eligible: Bool
        public var reason: String?
        public init(eligible: Bool, reason: String? = nil) { (self.eligible, self.reason) = (eligible, reason) }
    }

    /// A classic action refused with a code the page reads (`cloud.plan.required`, `cloud.classic.daemon_incompatible`)
    /// and the words it shows.
    public nonisolated struct ClassicRefusal: Error, Equatable, Sendable, LocalizedError {
        public var code: String
        public var message: String
        public init(code: String, message: String) { (self.code, self.message) = (code, message) }
        public var errorDescription: String? { message }
    }
}
