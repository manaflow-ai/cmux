public import CmuxNextAgentGit

public typealias AgentPaneGitScope = CmuxNextAgentGit.AgentPaneGitScope
public typealias AgentPaneGitDiffOptions = CmuxNextAgentGit.AgentPaneGitDiffOptions
public typealias AgentPaneGitRequest = CmuxNextAgentGit.AgentPaneGitRequest
public typealias AgentPaneGitFailure = CmuxNextAgentGit.AgentPaneGitFailure
public typealias AgentPaneGitWrite = CmuxNextAgentGit.AgentPaneGitWrite
public typealias AgentPaneGitStage = CmuxNextAgentGit.AgentPaneGitStage
public typealias AgentPaneGitDiscard = CmuxNextAgentGit.AgentPaneGitDiscard
public typealias AgentPaneGitPullRequest = CmuxNextAgentGit.AgentPaneGitPullRequest
public typealias AgentPaneGitReviewThread = CmuxNextAgentGit.AgentPaneGitReviewThread
public typealias AgentPaneLocalGitRunner = CmuxNextAgentGit.AgentPaneLocalGitRunner
package typealias AgentPaneGitHunk = CmuxNextAgentGit.AgentPaneGitHunk

nonisolated extension AgentPaneLocalGitRunner {
    /// Live local git runner backed by `AgentPaneGitStage`, `AgentPaneGitDiscard`, and `AgentPaneGitPullRequest`.
    public static let live = AgentPaneLocalGitRunner(
        stage: { request, repository in await AgentPaneGitStage.run(request, roots: [repository]) },
        discard: { request, repository in await AgentPaneGitDiscard.run(request, roots: [repository]) },
        reapply: { undo, repository in await AgentPaneGitDiscard.reapply(undo, cwd: repository, roots: [repository]) },
        pullRequest: { repository, push in await AgentPaneGitPullRequest.open(in: repository, push: push) }
    )
}
