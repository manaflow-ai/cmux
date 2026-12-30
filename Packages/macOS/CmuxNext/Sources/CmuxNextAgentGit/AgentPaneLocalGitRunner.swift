/// Local git operations backed by the agent pane's git runner (`AgentPaneLocalGitRunner.live`),
/// injected so `CmuxNextDiff` stays decoupled from `CmuxNextAgentPane`.
public nonisolated struct AgentPaneLocalGitRunner: Sendable {
    public var stage: @Sendable (AgentPaneGitStage, String) async -> String?
    public var discard: @Sendable (AgentPaneGitDiscard, String) async -> AgentPaneGitDiscard.Outcome
    public var reapply: @Sendable (AgentPaneGitDiscard.Undo, String) async -> String?
    public var pullRequest: @Sendable (String, @escaping @Sendable (String, String?) async throws -> Void) async -> AgentPaneGitPullRequest.Outcome

    public init(
        stage: @escaping @Sendable (AgentPaneGitStage, String) async -> String?,
        discard: @escaping @Sendable (AgentPaneGitDiscard, String) async -> AgentPaneGitDiscard.Outcome,
        reapply: @escaping @Sendable (AgentPaneGitDiscard.Undo, String) async -> String?,
        pullRequest: @escaping @Sendable (String, @escaping @Sendable (String, String?) async throws -> Void) async -> AgentPaneGitPullRequest.Outcome
    ) {
        self.stage = stage
        self.discard = discard
        self.reapply = reapply
        self.pullRequest = pullRequest
    }

    public static let unsupported = AgentPaneLocalGitRunner(
        stage: { _, _ in "The app refused the staging request." },
        discard: { _, _ in .failed("The app refused the revert request.") },
        reapply: { _, _ in "The app refused the revert request." },
        // retry-prompt-ok: opening a pull request is a user-initiated remote action with side effects
        pullRequest: { _, _ in .refused("The pull request could not be opened. Try again.") }
    )
}
