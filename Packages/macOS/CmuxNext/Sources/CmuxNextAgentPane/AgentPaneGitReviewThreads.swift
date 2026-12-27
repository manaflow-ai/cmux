import CmuxNextCompat
import Foundation

/// One review thread of the branch's pull request (cx-ncc.77.2, Codex desktop's inline PR
/// comments): where it sits in the diff and what reviewers said. `git.pullRequest` with
/// `{action: "threads"}` answers `{url, number, threads}` (no pull request: no url and none).
public nonisolated struct AgentPaneGitReviewThread: Equatable, Sendable {
    public struct Comment: Equatable, Sendable {
        /// The author's login; empty for a deleted account.
        public var author: String
        public var body: String
        /// An https link to the comment on GitHub, the only kind the page links.
        public var url: String?
    }

    public var path: String
    /// The line on the head (nil: outdated, the line is gone).
    public var line: Int?
    /// "additions" for a thread on the new side, "deletions" for one on a removed line.
    public var side: String
    public var resolved: Bool
    public var outdated: Bool
    /// The file differs here from the pull request's head (an edit, a commit not pushed, one not
    /// pulled), so `line` may name another line: the page lists it above the diff.
    public var moved = false
    public var comments: [Comment]

    static let maximumThreads = 100
    static let maximumComments = 50
    static let maximumBody = 20_000

    /// GraphQL's non-null mark, spelled apart so the crash ratchet does not read it as an unwrap.
    private static let required = "!"
    /// The read, with the pull request's owner, name and number as variables.
    static let query = """
        query($owner: String\(required), $name: String\(required), $number: Int\(required)) { repository(owner: $owner, name: $name) {
          pullRequest(number: $number) { reviewThreads(last: \(maximumThreads)) { nodes {
            isResolved isOutdated path line diffSide
            comments(first: \(maximumComments)) { nodes { author { login } body url } } } } } } }
        """

    var json: [String: Any] {
        [
            "path": path, "line": line.map { $0 as Any } ?? NSNull(), "side": side, "resolved": resolved, "outdated": outdated,
            "moved": moved,
            "comments": comments.map { ["author": $0.author, "body": $0.body, "url": $0.url.map { $0 as Any } ?? NSNull()] },
        ]
    }

    /// The JSON object in gh's output, which may have warnings around it.
    static func object(in text: String) -> [String: Any]? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}") else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8)) as? [String: Any]
    }

    /// The threads in the GraphQL answer, nil when it is not one.
    static func list(fromGraphQL text: String) -> [AgentPaneGitReviewThread]? {
        guard let object = object(in: text),
              let repository = (object["data"] as? [String: Any])?["repository"] as? [String: Any],
              let pullRequest = repository["pullRequest"] as? [String: Any],
              let nodes = (pullRequest["reviewThreads"] as? [String: Any])?["nodes"] as? [[String: Any]] else { return nil }
        return nodes.prefix(maximumThreads).compactMap { node in
            guard let path = node["path"] as? String, !path.isEmpty else { return nil }
            let comments = ((node["comments"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []).prefix(maximumComments)
            return AgentPaneGitReviewThread(
                path: path, line: node["line"] as? Int,
                side: (node["diffSide"] as? String)?.uppercased() == "LEFT" ? "deletions" : "additions",
                resolved: node["isResolved"] as? Bool ?? false, outdated: node["isOutdated"] as? Bool ?? false,
                comments: comments.map { comment in
                    let url = comment["url"] as? String
                    return Comment(author: (comment["author"] as? [String: Any])?["login"] as? String ?? "",
                                   body: String((comment["body"] as? String ?? "").prefix(maximumBody)),
                                   url: url.flatMap { AgentPaneGitPullRequest.isPullRequestURL($0) ? $0 : nil })
                })
        }
    }

}

extension AgentPaneGitPullRequest {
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
        // The page asks by itself, so the repository runs no program of its own here (`UntrustedGitRead`).
        // `config` exits 1 when the settings name no filter.
        let plain = AgentPaneGitProcess.environment()
        let filters = await AgentPaneGitProcess.output(UntrustedGitRead.filterListing(in: folder), timeout: localTimeout)
        guard filters.status == 0 || filters.status == 1,
              let blanked = UntrustedGitRead.environment(plain, blanking: filters.text) else { return nil }
        let command = ["diff", "--no-relative", "--name-only", "--no-renames", commit, "--"]
        let diff = await AgentPaneGitProcess.output(UntrustedGitRead.arguments(command, in: folder), environment: blanked, timeout: localTimeout)
        guard diff.status == 0 else { return nil }
        return Set(diff.text.split(separator: "\n").map(String.init))
    }
}
