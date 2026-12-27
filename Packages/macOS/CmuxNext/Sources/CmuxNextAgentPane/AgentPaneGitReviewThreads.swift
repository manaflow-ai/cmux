import CmuxNextAgentGit
import Foundation

nonisolated extension AgentPaneGitPullRequest {
    /// The review threads of `folder`'s branch's open pull request, read through acpmux
    /// (``AgentPaneGitHub``; a merged or closed one's are not this work's). A thread on a file that
    /// differs here from the pull request's head is marked moved; every one is when that head is
    /// not here to compare.
    @concurrent static func threads(in folder: String, github: GitHubCall = AgentPaneGitHubREST.call) async -> Outcome {
        let git = { (arguments: [String]) in await AgentPaneGitProcess.output(["-C", folder] + arguments, timeout: localTimeout) }
        guard let place = await branchPlace(git: git) else { return .threads(url: nil, number: nil, []) }
        let found: BranchPullRequest
        switch await branchPullRequest(place, github: github) {
        case .failure(let refusal): return .refused(refusal.message)
        case .success(let pull?) where pull.open: found = pull
        case .success: return .threads(url: nil, number: nil, [])
        }
        let parts = place.repository.split(separator: "/").map(String.init)
        let read = await github(["op": "graphql", "repo": place.repository, "query": AgentPaneGitReviewThread.query,
                                 "variables": ["owner": parts[0], "name": parts[1], "number": found.number] as [String: any Sendable]])
        guard read.ok, var threads = AgentPaneGitReviewThread.list(fromGraphQL: String(decoding: read.body, as: UTF8.self)) else {
            return .refused(read.refusal)
        }
        let changed = await changedSince(found.head, in: folder)
        for index in threads.indices where changed?.contains(threads[index].path) ?? true { threads[index].moved = true }
        return .threads(url: found.url, number: found.number, threads)
    }

    /// The files whose working copy differs from `commit` (repository-relative), nil when it can't tell.
    private static func changedSince(_ commit: String?, in folder: String) async -> Set<String>? {
        guard let commit, commit.count == 40 || commit.count == 64, commit.allSatisfy(\.isHexDigit) else { return nil }
        let diff = await AgentPaneGitProcess.output(["-C", folder, "diff", "--no-relative", "--name-only", "--no-renames", commit, "--"],
                                                    timeout: localTimeout)
        guard diff.status == 0 else { return nil }
        return Set(diff.text.split(separator: "\n").map(String.init))
    }
}
