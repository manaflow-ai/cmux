public import CmuxNextActions
import Foundation

/// Outcome of an async `pane.moveToMachine` request: awaited to completion, accepted/started without
/// tracked work, refused with a safe person-facing reason, or not run.
public enum AgentPaneMoveOutcome: Equatable, Sendable {
    case completed
    case started
    case refused(String)
    case notRun

    /// Performs `id` with `invocation` on `registry`, capturing and awaiting any async work its
    /// handler started, and maps the result to a safe `AgentPaneMoveOutcome`.
    @MainActor
    public static func perform(on registry: ActionRegistry, id: ActionID, invocation: ActionInvocation) async -> Self {
        var ran = false
        let work = registry.capturingWork { ran = registry.perform(id, invocation: invocation) }
        guard ran else { return .notRun }
        for task in work {
            if let failure = await task.value {
                return failure.notice(title: nil).map(Self.refused) ?? .notRun
            }
        }
        return work.isEmpty ? .started : .completed
    }

    @MainActor
    static func respond(machineID: String, session: String, newTab: Bool, header: AgentPaneHeaderHooks?,
                        consumeGesture: () -> Bool) async -> [String: Any] {
        guard !newTab, let header,
              header.moveTargets().contains(where: { $0.id == machineID }),
              consumeGesture() else {
            return AgentPaneReply.failure(code: "unavailable", message: "This chat cannot move to that machine.")
        }
        if let moveCompleted = header.moveToMachineCompleted {
            switch await moveCompleted(machineID, session) {
            case .completed: return AgentPaneReply.success(["ran": true, "completed": true])
            case .started: return AgentPaneReply.success(["ran": true])
            case .refused(let reason): return AgentPaneModel.refused(reason)
            case .notRun: return AgentPaneReply.failure(code: "unavailable", message: "This chat cannot move to that machine.")
            }
        }
        guard header.moveToMachine(machineID, session) else {
            return AgentPaneReply.failure(code: "unavailable", message: "This chat cannot move to that machine.")
        }
        return AgentPaneReply.success(["ran": true])
    }
}
