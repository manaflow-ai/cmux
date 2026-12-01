public import Foundation
import os

/// `cloud.forkPlace {machine, clientKey}`: AutoCloud's new chat from a chat on a Cloud machine (RFD 0168
/// row 2b, acpmux `fork_place.rs`, behind `cloud.autoCloud`). The daemon answered `fork {at: "fork",
/// machine, clientKey}`; the App forks that machine with the person's own token (a Cloud machine holds no
/// creator credential) and answers `{fork, forkMs}`, and the page starts the chat on the copy
/// (`cloud.startChat {machine}`), or on the daemon's fallback placement when the fork is refused, fails or
/// outlasts its bound (forkFallback.ts `startOnForkOrFallback`). Only on the person's own fresh gesture
/// (the Send that asked), only for the pane's own Cloud machine; the gesture is not spent, so the start
/// that follows keeps it. `clientKey` is the start's key: a retry answers the same copy, never a second.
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

    /// The App's side: as ``AgentPaneForkFirst/run(still:_:)``, `{fork, forkMs}`, `not_cloud` or `fork_failed`.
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
        return AgentPaneReply.success(["fork": copy, "forkMs": ms])
    }

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-pane.fork-place")
}

extension AgentPaneModel {
    /// ``AgentPaneForkPlace``: only on the person's fresh gesture (never one posted under Computer use),
    /// which stays for the start.
    func forkPlace(_ fork: AgentPaneForkPlace) async -> [String: Any] {
        guard let onCloudForkPlace, !chatIsElsewhere else { return Self.unsupported("cloud.forkPlace") }
        guard transport.gestures.isAvailable else { return Self.transportFailure(.gestureRequired) }
        return await onCloudForkPlace(fork)
    }
}
