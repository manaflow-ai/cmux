public import Foundation

/// `cloud.forkPlace {machine, clientKey}`: AutoCloud's new chat from a chat on a Cloud machine (RFD 0168
/// row 2b, acpmux `fork_place.rs`, behind `cloud.autoCloud`). The daemon answered `fork {at: "fork",
/// machine, clientKey}`; the App forks that machine with the person's own token (a Cloud machine holds no
/// creator credential) and answers `{fork, forkMs}`, and the page starts the chat on the copy
/// (`cloud.startChat {machine}`), or on the daemon's fallback placement when the fork is refused, fails or
/// outlasts its bound (forkFallback.ts `startOnForkOrFallback`). Only on the person's own fresh gesture
/// (the Send that asked), only for the machine under the pane's own recorded session; the gesture is not
/// spent, so the start that follows keeps it. `clientKey` is the start's key: a retry answers the same
/// copy, never a second.
public nonisolated struct AgentPaneForkPlace: Equatable, Sendable {
    public var machine: String
    public var clientKey: String

    public init?(params: [String: Any]?) {
        guard let machine = params?["machine"] as? String, AgentPaneForkFirst.isMachine(machine),
              let clientKey = params?["clientKey"] as? String,
              clientKey.range(of: #"^[^\x00-\x1f]{1,128}$"#, options: .regularExpression) != nil else { return nil }
        self.machine = machine
        self.clientKey = clientKey
    }

    /// The same fork as "Fork first" (``AgentPaneForkFirst/run(still:_:)``): the App's one runner forks only
    /// the machine under `session`, the pane's recorded chat, with no permission to answer after it.
    func asForkFirst(session: String) -> AgentPaneForkFirst {
        AgentPaneForkFirst(sessionId: session, permissionId: "fork-place", optionId: "fork-place", machine: machine, clientKey: clientKey)
    }
}

extension AgentPaneModel {
    /// ``AgentPaneForkPlace``: only a chat on another machine, its own chat, on the person's fresh gesture
    /// (never one posted under Computer use), which stays for the start. Answers `{fork, forkMs}`,
    /// `not_cloud` or `fork_failed`.
    func forkPlace(_ fork: AgentPaneForkPlace) async -> [String: Any] {
        guard let onCloudForkFirst, remoteChat, let sessionId else { return Self.unsupported("cloud.forkPlace") }
        guard transport.gestures.isAvailable else { return Self.transportFailure(.gestureRequired) }
        let reply = await onCloudForkFirst(fork.asForkFirst(session: sessionId))
        guard reply["ok"] as? Bool == true, let value = reply["value"] as? [String: Any],
              value["fork"] is String, value["forkMs"] is Int else {
            return reply["ok"] as? Bool == false ? reply : AgentPaneReply.failure(code: "fork_failed", message: "fork_failed")
        }
        return AgentPaneReply.success(value)
    }
}
