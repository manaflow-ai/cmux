import Foundation

/// Every stale folder's pull request in a few batched GraphQL reads, in place of one `gh pr view`
/// per folder.
///
/// A `gh pr view` in a folder costs at least one GraphQL call on the user's login (its branch's
/// pull requests, and with more than one remote a repository-network call too). The sidebar
/// rechecks every open folder together each five minutes, so a tree of 40 lanes spent 40 calls in a
/// burst every five minutes, measured as the user's unlogged GraphQL spend on 2026-11-29. Here the
/// branch and repository come from local `git` (nothing on the network), then one GraphQL read per
/// ``batchSize`` folders finds each branch's pull request, and one ``read(urls:)`` reads them all:
/// two calls for up to 50 folders.
nonisolated extension AgentChatPullRequestReader {
    /// Runs `git` for a test: its arguments and folder in, its output out (nil when it fails).
    typealias GitRunner = @Sendable (_ arguments: [String], _ folder: String) async -> String?

    /// What `gh pr view` in a folder resolves locally before it asks GitHub: the base repository and
    /// the head as gh labels it (`branch`, or `owner:branch` for a fork's).
    struct FolderHead: Equatable, Sendable {
        var owner: String
        var name: String
        var head: String

        /// The branch name the head label ends with.
        var branch: String { head.split(separator: ":", maxSplits: 1).last.map(String.init) ?? head }
    }

    /// The pull request of each folder's branch, by folder: nil when its branch has none; a folder
    /// whose read failed is left out, so its last answer stands. A folder `git` cannot place on one
    /// github.com repository (no repository, a detached head, another host, several remotes and no
    /// `gh repo set-default`) is read with its own `gh pr view`, as before.
    public func read(folders: [String]) async -> [String: AgentPanePullRequest?] {
        var heads: [(folder: String, head: FolderHead)] = []
        var others: [String] = []
        for folder in folders {
            if let head = await folderHead(folder) { heads.append((folder, head)) } else { others.append(folder) }
        }
        var answers: [String: AgentPanePullRequest?] = [:]
        var found: [String: String] = [:]
        for start in stride(from: 0, to: heads.count, by: Self.batchSize) {
            let batch = Array(heads[start..<min(start + Self.batchSize, heads.count)])
            var arguments = ["api", "graphql", "--hostname", "github.com", "-f", "query=" + Self.branchQuery(batch.map(\.head))]
            for (index, entry) in batch.enumerated() { arguments += ["-f", "b\(index)=\(entry.head.branch)"] }
            guard let data = await run(arguments, in: nil, anyExit: true, kind: .branches) else { continue }
            found.merge(Self.pullRequestURLs(fromGraphQL: data, batch.map(\.head), folders: batch.map(\.folder))) { $1 }
            // GitHub's points left are under the floor: the next batch would spend what the user's own gh needs.
            if let rate = Self.rateLimit(fromGraphQL: data), rate.remaining < AgentReplyPullRequests.Budget.hardFloor { break }
        }
        // A folder GitHub answered for with no pull request has none.
        for (folder, url) in found where url.isEmpty { answers[folder] = .some(nil) }
        let urls = Array(Set(found.values.filter { !$0.isEmpty })).sorted()
        if !urls.isEmpty {
            let read = await read(urls: urls)
            for (folder, url) in found where !url.isEmpty {
                if let answer = read[url] { answers[folder] = answer }
            }
        }
        for folder in others { answers[folder] = await read(in: folder) }
        return answers
    }

    /// The query for `heads`: alias `p<i>` is the i-th base repository's newest pull requests from
    /// branch `$b<i>`, with just what picking one needs, as `gh pr view` asks for them (30, newest
    /// created first, any state), and the repository's default branch.
    static func branchQuery(_ heads: [FolderHead]) -> String {
        let variables = heads.indices.map { "$b\($0): String!" }.joined(separator: ", ")
        let aliases = heads.enumerated().map { index, head in
            "p\(index): repository(owner: \"\(head.owner)\", name: \"\(head.name)\") { defaultBranchRef { name } "
                + "pullRequests(headRefName: $b\(index), first: 30, orderBy: { field: CREATED_AT, direction: DESC }) "
                + "{ nodes { url state headRefName isCrossRepository headRepositoryOwner { login } } } }"
        }
        return "query(\(variables)) { \(rateLimitField) \(aliases.joined(separator: " ")) }"
    }

    /// Each folder's pull request URL in a branch query's answer, picked as `gh pr view` picks it:
    /// among those whose head label is the folder's, the open one, else the newest, and on the
    /// default branch only an open one. Empty for a folder GitHub answered for that has none; a
    /// folder the answer does not cover is left out.
    static func pullRequestURLs(fromGraphQL data: Data, _ heads: [FolderHead], folders: [String]) -> [String: String] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let answers = object["data"] as? [String: Any] else { return [:] }
        var result: [String: String] = [:]
        for (index, head) in heads.enumerated() {
            guard let repository = answers["p\(index)"] as? [String: Any] else { continue }
            let defaultBranch = (repository["defaultBranchRef"] as? [String: Any])?["name"] as? String
            let nodes = ((repository["pullRequests"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []
            let matching = nodes.filter { node in
                let branch = node["headRefName"] as? String ?? ""
                let owner = (node["headRepositoryOwner"] as? [String: Any])?["login"] as? String ?? ""
                let label = node["isCrossRepository"] as? Bool == true ? "\(owner):\(branch)" : branch
                return label == head.head && (node["state"] as? String == "OPEN" || defaultBranch != head.head)
            }
            let pick = matching.first { $0["state"] as? String == "OPEN" } ?? matching.first
            result[folders[index]] = pick?["url"] as? String ?? ""
        }
        return result
    }

    /// `folder`'s base repository and head label, read with local `git` as `gh pr view` resolves
    /// them; nil when it is not one github.com repository and branch (gh then decides).
    func folderHead(_ folder: String) async -> FolderHead? {
        guard let branch = await git(["symbolic-ref", "-q", "--short", "HEAD"], in: folder)?
                  .trimmingCharacters(in: .whitespacesAndNewlines), !branch.isEmpty,
              let config = await git(["config", "-z", "--get-regexp", #"^(remote|branch)\."#], in: folder) else { return nil }
        return Self.folderHead(branch: branch, config: config)
    }

    /// The head from `git config -z --get-regexp '^(remote|branch)\.'`'s output: the base is the
    /// remote `gh repo set-default` marked, else the only github.com remote; the head is the
    /// branch's merge ref on its tracking remote, owner-prefixed when that remote is another
    /// repository's.
    static func folderHead(branch: String, config: String) -> FolderHead? {
        var values: [String: String] = [:]
        for entry in config.split(separator: "\0") {
            let parts = entry.split(separator: "\n", maxSplits: 1).map(String.init)
            // The last value wins, as git reads a key set twice.
            if parts.count == 2 { values[parts[0].lowercased()] = parts[1] }
        }
        // Remote names are case-sensitive in git, but config keys' sections fold: match folded.
        var remotes: [String: (owner: String, name: String)] = [:]
        var resolved: [String: String] = [:]
        for (key, value) in values where key.hasPrefix("remote.") {
            let remote = String(key.dropFirst("remote.".count))
            if remote.hasSuffix(".url"), let repository = githubRepository(value) {
                remotes[String(remote.dropLast(".url".count))] = repository
            } else if remote.hasSuffix(".gh-resolved") {
                resolved[String(remote.dropLast(".gh-resolved".count))] = value
            }
        }
        let base: (owner: String, name: String)
        if resolved.count == 1, let (remote, value) = resolved.first {
            if value == "base", let repository = remotes[remote] {
                base = repository
            } else {
                let parts = value.split(separator: "/").map(String.init)
                guard parts.count == 2, plain(parts[0]), plain(parts[1]) else { return nil }
                base = (parts[0], parts[1])
            }
        } else if resolved.isEmpty, remotes.count == 1, let only = remotes.values.first {
            base = only
        } else {
            return nil
        }
        let section = "branch.\(branch.lowercased())"
        var head = branch
        if let merge = values[section + ".merge"], merge.hasPrefix("refs/heads/") { head = String(merge.dropFirst("refs/heads/".count)) }
        if let remote = values[section + ".remote"], let tracking = remotes[remote.lowercased()],
           tracking.owner.lowercased() != base.owner.lowercased() || tracking.name.lowercased() != base.name.lowercased() {
            head = tracking.owner + ":" + head
        }
        return FolderHead(owner: base.owner, name: base.name, head: head)
    }

    /// `owner/name` of a github.com remote URL (`https://github.com/o/r(.git)`, `git@github.com:o/r`,
    /// `ssh://git@github.com/o/r`); nil for another host.
    static func githubRepository(_ url: String) -> (owner: String, name: String)? {
        var path: Substring
        if let range = url.range(of: "github.com:"), url.hasPrefix("git@") {
            path = url[range.upperBound...]
        } else if let components = URLComponents(string: url), components.host?.lowercased() == "github.com", components.port == nil {
            path = Substring(components.path.drop { $0 == "/" })
        } else {
            return nil
        }
        if path.hasSuffix(".git") { path = path.dropLast(4) }
        if path.hasSuffix("/") { path = path.dropLast() }
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count == 2, plain(parts[0]), plain(parts[1]) else { return nil }
        return (parts[0], parts[1])
    }

    private static func plain(_ s: String) -> Bool {
        !s.isEmpty && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
    }

    /// `git` in `folder` (local only, never the network), its output; nil when it fails.
    func git(_ arguments: [String], in folder: String) async -> String? {
        if let gitRunner { return await gitRunner(arguments, folder) }
        let folders = (environment["PATH"] ?? "").split(separator: ":").map(String.init) + Self.installFolders + ["/usr/bin"]
        guard let git = folders.filter({ $0.hasPrefix("/") }).map({ $0 + "/git" })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        let environment = Self.environment(environment)
        return await withCheckedContinuation { continuation in
            Self.queue.addOperation {
                let data = Self.run(git, arguments: ["-C", folder] + arguments, in: folder, environment: environment,
                                    timeout: .seconds(5), anyExit: false)
                continuation.resume(returning: data.flatMap { String(data: $0, encoding: .utf8) })
            }
        }
    }
}
