import CmuxNextDaemon

/// The half-created rules, asked of Rust (cmux-tui/crates/cmux-app-workspace-creation,
/// `half_created.rs`, ops `workspace_creation_failure_plan`, `_failure_end`, `_populating`).
extension EmptyWorkspaceRepair {
    /// The step of a create that failed.
    nonisolated enum FailedStep: String, Codable { case createWorkspace, firstTab }

    /// What a failed step does: `closes` closes the key.
    nonisolated struct FailurePlan: Codable { var refused: Bool; var closes: Bool }

    /// One populate's end: the key's next state, whether it leaves the kept set and whether the
    /// failure is recorded.
    struct PopulateEnd { var state: FirstTerminal?; var clearsKept: Bool; var recordsFailure: Bool }

    private nonisolated struct RepairState: Codable {
        var kind: String
        var count: Int?

        init(_ state: FirstTerminal?) {
            switch state {
            case nil: kind = "none"
            case .populating(let count)?: kind = "populating"; self.count = count
            case .awaitingPane?: kind = "awaitingPane"
            case .closing?: kind = "closing"
            }
        }

        /// The state (`.some(nil)`: none); nil for a state the create does not move (none come back).
        var firstTerminal: FirstTerminal?? {
            switch kind {
            case "none": .some(nil)
            case "populating": count.map { Optional(FirstTerminal.populating($0)) }
            case "awaitingPane": .some(.awaitingPane)
            case "closing": .some(.closing)
            default: nil
            }
        }
    }

    private nonisolated struct PlanRequest: Encodable { var step: FailedStep; var kind: String }
    private nonisolated struct EndRequest: Encodable { var plan: FailurePlan; var closeFailed: Bool }
    private nonisolated struct EndReply: Decodable { var keptAfterFailedClose: Bool }
    private nonisolated struct PopulateFinish: Encodable { var succeeded: Bool; var kept: Bool }
    private nonisolated struct PopulateRequest: Encodable { var state: RepairState; var finish: PopulateFinish? }
    private nonisolated struct PopulateReply: Decodable { var state: RepairState; var clearsKept: Bool; var recordsFailure: Bool }

    /// A failed `step` that threw `error`; no answer: close, unless a refused create.
    static func failurePlan(_ step: FailedStep, _ error: Error) -> FailurePlan {
        let command = (error as? DaemonError).map { if case .command = $0 { true } else { false } } ?? false
        return WorkspaceCreationFFI.call("failure_plan", PlanRequest(step: step, kind: command ? "command" : "other"), as: FailurePlan.self)
            ?? FailurePlan(refused: false, closes: true)
    }

    /// Whether a failed create whose close failed (`closeFailed`) keeps its key for the repair.
    static func keepsAfterFailedClose(_ plan: FailurePlan, closeFailed: Bool) -> Bool {
        WorkspaceCreationFFI.call("failure_end", EndRequest(plan: plan, closeFailed: closeFailed), as: EndReply.self)?
            .keptAfterFailedClose ?? closeFailed
    }

    /// A populate of `state` beginning (`finish` nil) or ending; nil when the library does not answer.
    static func populate(_ state: FirstTerminal?, finish: (succeeded: Bool, kept: Bool)?) -> PopulateEnd? {
        let request = PopulateRequest(state: RepairState(state), finish: finish.map { PopulateFinish(succeeded: $0.succeeded, kept: $0.kept) })
        guard let reply = WorkspaceCreationFFI.call("populating", request, as: PopulateReply.self),
              let next = reply.state.firstTerminal else { return nil }
        return PopulateEnd(state: next, clearsKept: reply.clearsKept, recordsFailure: reply.recordsFailure)
    }
}
