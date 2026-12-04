import Foundation

/// `workspace.agent_start.get` from a phone (I17): where a new agent chat of a workspace starts,
/// the daemon's answer the Mac's own New Agent Chat reads (its chosen folder, a terminal's folder,
/// else the workspace's private agent-home folder). A read with no idempotency key, and never a
/// `cwd` seed: the daemon checks a seed on disk, and a phone's would tell it which folders exist on
/// the Mac. Mirrors cmux-mobile-host's `agent_start_refusal` (policy.rs).
extension DaemonLanePolicy {
    /// Why a phone's `workspace.agent_start.get` is refused, or nil: the current machine and session,
    /// one workspace id (`ws_…`) and nothing else, no idempotency key (a read).
    static func agentStartRefusal(_ object: [String: Any]) -> String? {
        let operation = "workspace.agent_start.get"
        guard let params = object["params"] as? [String: Any] else { return "params is not an object" }
        if let key = params.keys.sorted().first(where: { !["machine", "session", "workspace"].contains($0) }) {
            return "\(operation) does not take \(key) from a phone"
        }
        for key in ["machine", "session"] {
            guard let value = params[key], value as? String != "current" else { continue }
            return "\(key) must be current"
        }
        if object["idempotency_key"] != nil { return "\(operation) takes no idempotency_key" }
        guard let workspace = params["workspace"] as? String, workspace.hasPrefix("ws_"), shortID(workspace, max: 128) else {
            return "\(operation) needs a workspace of this Mac"
        }
        return nil
    }
}
