import Foundation

/// The Changes view's Create PR (cx-tcwj, Codex desktop's): `git.pullRequest` with `{cwd}`. The
/// App opens the pull request of the chat's checked-out branch with the GitHub CLI: the open one
/// when the branch has one, else `gh pr create --web` (only when gh says the branch has none: a
/// failed lookup opens nothing). With no `gh` here, the lookups go through acpmux (the cmux GitHub
/// App, AgentPaneGitBranchPullRequest.swift) and the browser opens the same compare form. It answers the compare-form URL that gh opened. Before asking
/// `gh`, it asks the session host's Rust `git.push` mutation to push the branch and set its
/// upstream when needed; that mutation never force-pushes and reports actionable remote errors.
/// It needs a real click or key in the pane, a chat on this
/// Mac and `cwd` inside the pane's folders; gh never prompts, and each step has a deadline. A
/// worktree chat's branch targets the branch it was made from (cx-lyqio.6), not the default.
public nonisolated struct AgentPaneGitPullRequest: Equatable, Sendable {
    /// The chat's folder, absolute.
    public let cwd: String
    /// `{action: "threads"}`: read the pull request's review threads instead (cx-ncc.77.2,
    /// AgentPaneGitReviewThreads.swift); a read needs no click.
    public let readsThreads: Bool
    /// `{action: "merge", number, url}`: merge that pull request, the one the page showed
    /// (cx-ncc.77.4, AgentPaneGitMerge.swift).
    public let merges: Int?
    public let mergeURL: String?

    public init?(params: [String: Any]?) {
        guard let cwd = params?["cwd"] as? String, cwd.hasPrefix("/"), !cwd.contains("\0") else { return nil }
        self.cwd = cwd
        readsThreads = params?["action"] as? String == "threads"
        if params?["action"] as? String == "merge" {
            guard let number = params?["number"] as? Int, number > 0, let url = params?["url"] as? String,
                  Self.isPullRequestURL(url) else { return nil }
            merges = number
            mergeURL = url
        } else {
            merges = nil
            mergeURL = nil
        }
    }

    /// The pull request the run opened (or the threads it read), or why it did not.
    public enum Outcome: Equatable, Sendable {
        case opened(url: String, number: Int?)
        /// `gh pr create --web` opened the compare form itself; no second browser open is needed.
        case formOpened(url: String)
        case threads(url: String?, number: Int?, [AgentPaneGitReviewThread])
        case merged(url: String, number: Int, queued: Bool)
        case refused(String)
    }

    /// An https address, the only kind the page links.
    package static func isPullRequestURL(_ text: String) -> Bool {
        text.hasPrefix("https://") && !text.contains(where: \.isWhitespace)
    }
}
