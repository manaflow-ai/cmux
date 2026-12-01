public import Foundation
import os

/// `cloud.forkForChat {machine, clientKey}`: a new chat started from a Cloud chat's own page goes to
/// a fork of that chat's machine (cmuxterm-hq RFD 0168 piece 2b, behind `cloud.autoCloud`). The
/// daemon decides (acpmux `fork_place.rs`, `_acpmux/place_chat` answers `fork {machine, clientKey}`);
/// the App performs the fork with the person's own token, since a Cloud machine holds no creator
/// credential. The page then starts the chat on the copy as an explicit Cloud pick does
/// (`cloud.startChat {machine}`), or on the reply's fallback placement when this refuses or fails
/// (forkFallback.ts).
public nonisolated struct AgentPaneForkForChat: Equatable, Sendable {
    /// The parent machine; the App forks it only when it is the pane's own Cloud machine.
    public var machine: String
    /// The daemon's key: a retry answers the same copy, never a second one.
    public var clientKey: String

    public init?(params: [String: Any]?) {
        guard let machine = params?["machine"] as? String, AgentPaneForkFirst.isMachine(machine),
              let clientKey = params?["clientKey"] as? String,
              clientKey.range(of: #"^[^\x00-\x1f]{1,128}$"#, options: .regularExpression) != nil else { return nil }
        self.machine = machine
        self.clientKey = clientKey
    }

    /// The App's side: forks with `call` (the app server's `cloud.machine.fork`, the person's own
    /// credential; it answers the copy's id) while `still` holds before and after it, and answers
    /// `{fork, forkMs}`, `not_cloud` or `fork_failed`.
    @MainActor
    public func run(still: @MainActor () -> Bool, _ call: @MainActor () async throws -> String?) async -> [String: Any] {
        guard still() else { return AgentPaneReply.failure(code: "not_cloud", message: "not_cloud") }
        let started = ContinuousClock.now
        let copy: String?
        do { copy = try await call() } catch {
            Self.logger.error("fork for a new chat failed: \(String(describing: type(of: error)), privacy: .public)")
            return AgentPaneReply.failure(code: "fork_failed", message: "fork_failed")
        }
        let ms = Int(((ContinuousClock.now - started) / .milliseconds(1)).rounded())
        guard let copy, AgentPaneForkFirst.isMachine(copy), copy != machine else {
            return AgentPaneReply.failure(code: "fork_failed", message: "fork_failed")
        }
        Self.logger.info("forked \(machine, privacy: .public) for a new chat: \(copy, privacy: .public) in \(ms) ms")
        guard still() else { return AgentPaneReply.failure(code: "not_cloud", message: "not_cloud") }
        return AgentPaneReply.success(["fork": copy, "forkMs": ms])
    }

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-pane.fork-for-chat")
}

extension AgentPaneModel {
    /// ``AgentPaneForkForChat``: only a new chat (no session yet) on a page of another machine.
    func forkForChat(_ fork: AgentPaneForkForChat) async -> [String: Any] {
        guard let onCloudForkForChat, remoteChat, sessionId == nil else { return Self.unsupported("cloud.forkForChat") }
        return await onCloudForkForChat(fork)
    }
}
