internal import CCmuxAgentPanePolicyFFI
import CmuxNextCompat
import Foundation

/// ``AgentPaneHostError``'s retry classes and a failed handshake's `error.details`, run by
/// cmux-agent-pane-policy (`handshake_reply.rs`, the `handshake_reply` op). Swift keeps only the
/// call: the error's facts go in, the classes and details come back.
nonisolated extension AgentPaneHostError {
    /// Whether the page's own retries can outlast this failure, so the pane shows nothing while it
    /// lasts (`details.reconnecting`; webviews hostRetry.ts `hostErrorShows`). Leo, 2026-10-29:
    /// "STOP SHOWING FUCKING BULLSHIT ON LOAD". The rule is `HostError::is_transient`. A policy
    /// that cannot answer keeps the page retrying, as an unclassified error does (#45047).
    var isTransient: Bool { Self.handshakeReply(["step": "host_error", "error": policyFacts])?["transient"] as? Bool ?? true }

    /// Whether the host is carrying out a planned restart or start of acpmux, so the page's link is
    /// not down for it (`details.handoff`; Leo, 2026-11-22: "surely we can think of better fixes
    /// than random timing which can shift"). The rule is `HostError::is_planned_restart`.
    var isPlannedRestart: Bool {
        Self.handshakeReply(["step": "host_error", "error": policyFacts])?["planned_restart"] as? Bool ?? false
    }

    /// The start of a foreign-home refusal's `reason` (Rust `FOREIGN_HOME_REASON`).
    static let foreignHomeReason = "it serves the acpmux home "

    /// The failed handshake's `error.details` (nil: none) and whether it offers Restart acpmux, for
    /// `error`: the host's own error, a host's refusal (``AgentPaneHostRefusal``), or another.
    static func failureDetails(for error: any Error) -> (details: [String: Any]?, restartAcpmux: Bool) {
        let refusal = error as? any AgentPaneHostRefusal
        var request: [String: Any] = ["step": "failure", "refusal": refusal != nil]
        if let hostError = error as? AgentPaneHostError { request["error"] = hostError.policyFacts }
        if let machine = refusal?.machineName { request["machine_name"] = machine }
        guard let reply = handshakeReply(request) else { return (["reconnecting": true], false) }
        return (reply["details"] as? [String: Any], reply["restart_acpmux"] as? Bool ?? false)
    }

    /// The facts the rules read: the case's name and, for a refusal, whether its holder and owner
    /// are known and its reason.
    var policyFacts: [String: Any] {
        switch self {
        case .acpmuxNotFound: ["case": "acpmuxNotFound"]
        case .daemonFailed(_, let cause): ["case": "daemonFailed", "cause": cause.policyName]
        case .daemonRestarting: ["case": "daemonRestarting"]
        case .daemonStopped: ["case": "daemonStopped"]
        case .chiefStopped: ["case": "chiefStopped"]
        case .chiefStarting: ["case": "chiefStarting"]
        case .daemonRefused(let holder, _, let reason, _, let owner):
            ["case": "daemonRefused", "holder": holder != nil, "owner": owner != nil, "reason": reason]
        case .timedOut: ["case": "timedOut"]
        }
    }

    private static func handshakeReply(_ request: [String: Any]) -> [String: Any]? {
        guard let body = try? JSONSerialization.data(withJSONObject: request) else { return nil }
        var out = CmuxAgentPaneBytes(ptr: nil, len: 0)
        defer { cmux_agent_pane_policy_bytes_free(out) }
        let code = bridgeCall("agent_pane_policy.handshake_reply") {
            body.withUnsafeBytes { raw in
                cmux_agent_pane_policy_call(nil, "handshake_reply", raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &out)
            }
        }
        guard code == 0, let bytes = out.ptr, out.len > 0 else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(bytes: bytes, count: out.len))) as? [String: Any]
    }
}

nonisolated extension AcpmuxFailureCause {
    /// The cause's name in the `handshake_reply` op (Rust `Cause`).
    var policyName: String {
        switch self {
        case .replacedBundle: "replacedBundle"
        case .foreignHome: "foreignHome"
        case .peerRefused: "peerRefused"
        case .noWebSocket: "noWebSocket"
        case .exited: "exited"
        case .personRestart: "personRestart"
        case .refused: "refused"
        case .other: "other"
        }
    }
}
