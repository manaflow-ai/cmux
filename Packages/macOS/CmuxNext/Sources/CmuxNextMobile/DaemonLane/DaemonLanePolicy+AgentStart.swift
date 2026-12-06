import Foundation

/// `workspace.agent_start.get` from a phone (I17): where a new agent chat of a workspace starts,
/// the daemon's answer the Mac's own New Agent Chat reads (its chosen folder, a terminal's folder,
/// else the workspace's private agent-home folder). A read with no idempotency key, with an
/// absolute `cwd` seed as the Mac's pane names one (a paired phone may see the Mac's folders:
/// pairing is its only gate, 2026-12-05). Mirrors cmux-mobile-host's `agent_start_refusal` (policy.rs).
extension DaemonLanePolicy {
    /// Why a phone's `workspace.agent_start.get` is refused, or nil: the current machine and session,
    /// one workspace id (`ws_…`), an optional absolute `cwd` seed, no idempotency key (a read).
    static func agentStartRefusal(_ object: [String: Any]) -> String? {
        let operation = "workspace.agent_start.get"
        guard let params = object["params"] as? [String: Any] else { return "params is not an object" }
        if let key = params.keys.sorted().first(where: { !["machine", "session", "workspace", "cwd"].contains($0) }) {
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
        if let cwd = params["cwd"], (cwd as? String).map({ !$0.hasPrefix("/") || $0.utf8.count > 4096
            || $0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } }) ?? true {
            return "\(operation) takes an absolute cwd"
        }
        return nil
    }
}
