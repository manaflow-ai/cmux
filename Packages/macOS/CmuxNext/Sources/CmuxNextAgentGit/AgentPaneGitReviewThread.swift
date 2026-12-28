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

        public init(author: String, body: String, url: String? = nil) {
            self.author = author
            self.body = body
            self.url = url
        }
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

    public init(path: String, line: Int?, side: String, resolved: Bool, outdated: Bool, moved: Bool = false, comments: [Comment]) {
        self.path = path
        self.line = line
        self.side = side
        self.resolved = resolved
        self.outdated = outdated
        self.moved = moved
        self.comments = comments
    }

    package static let maximumThreads = 100
    package static let maximumComments = 50
    package static let maximumBody = 20_000

    /// GraphQL's non-null mark, spelled apart so the crash ratchet does not read it as an unwrap.
    private static let required = "!"
    /// The read, with the pull request's owner, name and number as variables.
    package static let query = """
        query($owner: String\(required), $name: String\(required), $number: Int\(required)) { repository(owner: $owner, name: $name) {
          pullRequest(number: $number) { reviewThreads(last: \(maximumThreads)) { nodes {
            isResolved isOutdated path line diffSide
            comments(first: \(maximumComments)) { nodes { author { login } body url } } } } } } }
        """

    package var json: [String: Any] {
        [
            "path": path, "line": line.map { $0 as Any } ?? NSNull(), "side": side, "resolved": resolved, "outdated": outdated,
            "moved": moved,
            "comments": comments.map { ["author": $0.author, "body": $0.body, "url": $0.url.map { $0 as Any } ?? NSNull()] },
        ]
    }

    /// The JSON object in gh's output, which may have warnings around it.
    package static func object(in text: String) -> [String: Any]? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}") else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8)) as? [String: Any]
    }

    /// The threads in the GraphQL answer, nil when it is not one.
    package static func list(fromGraphQL text: String) -> [AgentPaneGitReviewThread]? {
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
