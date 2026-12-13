public import CmuxNextAgentPane
public import CmuxNextCloud

extension CloudStrings {
    /// The pane's reason for a refused or failed keyed start (the API Worker's codes, backend cloud-acpmux.ts); `text` words any other error.
    nonisolated public static func approvalsFailure(_ error: CloudAPIError, text: (CloudAPIError) -> String) -> AgentPaneRemoteApprovals.Failure {
        guard case let .http(_, code, _, _, _) = error else { return .failed(text(error)) }
        switch code {
        case "cloud.acpmux.unsupported": return .daemonTooOld
        case "cloud.machine.not_running": return .machineNotRunning
        case "cloud.acpmux.not_single_owner", "cloud.acpmux.team_vm": return .notSingleOwner
        case "cloud.acpmux.start_failed": return .daemonTookNoKey(nil)
        case "cloud.acpmux.holds_failed": return .keyNotHeld
        default: return .failed(text(error))
        }
    }
}
