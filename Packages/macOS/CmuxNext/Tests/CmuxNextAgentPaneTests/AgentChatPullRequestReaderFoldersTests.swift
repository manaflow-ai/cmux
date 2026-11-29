@testable import CmuxNextAgentPane
import Foundation
import Testing

/// The sidebar's folders spend the user's own GitHub quota (Leo 2026-11-07: "I assume this goes from
/// what the individual user pulls, and so that uses their GitHub quota... batch it"). Before, each
/// folder was one `gh pr view`; a recheck of 40 lanes was a 40-call burst on the login every five
/// minutes. Now local git places each folder and two batched GraphQL calls answer them all.
struct AgentChatPullRequestReaderFoldersTests {
    /// A fake gh: the branch query answers each `$b<i>` with an open pull request numbered `i + 1`;
    /// the full read answers each `issueOrPullRequest(number: N)` with an open pull request N.
    private static let gh: AgentChatPullRequestReader.Runner = { arguments, _ in
        let query = arguments.first { $0.hasPrefix("query=") } ?? ""
        if query.contains("pullRequests(headRefName") {
            var aliases: [String] = []
            for argument in arguments where argument.hasPrefix("b") && argument.contains("=") {
                let parts = argument.split(separator: "=", maxSplits: 1).map(String.init)
                guard let index = Int(parts[0].dropFirst()) else { continue }
                aliases.append("""
                    "p\(index)":{"defaultBranchRef":{"name":"main"},"pullRequests":{"nodes":[
                     {"url":"https://github.com/o/r/pull/\(index + 1)","state":"OPEN","headRefName":"\(parts[1])",
                      "isCrossRepository":false,"headRepositoryOwner":{"login":"o"}}]}}
                    """)
            }
            return Data("{\"data\":{\(aliases.joined(separator: ","))}}".utf8)
        }
        if query.contains("issueOrPullRequest") {
            let numbers = query.components(separatedBy: "issueOrPullRequest(number: ").dropFirst()
                .compactMap { Int($0.prefix { $0.isNumber }) }
            let aliases = numbers.enumerated().map { index, number in
                """
                "p\(index)":{"issueOrPullRequest":{"__typename":"PullRequest","url":"https://github.com/o/r/pull/\(number)",
                 "number":\(number),"title":"Lane \(number)","state":"OPEN","isDraft":false,"mergeable":"MERGEABLE",
                 "createdAt":"2026-11-01T00:00:00Z","mergedAt":null,"additions":1,"deletions":1,"commits":{"nodes":[]}}}
                """
            }
            return Data("{\"data\":{\(aliases.joined(separator: ","))}}".utf8)
        }
        // `gh pr view` in a folder: one open pull request.
        return Data("""
            {"url":"https://github.com/o/r/pull/1","number":1,"title":"Lane","state":"OPEN","isDraft":false,"mergeable":"MERGEABLE",
             "createdAt":"2026-11-01T00:00:00Z","additions":1,"deletions":1,"statusCheckRollup":[]}
            """.utf8)
    }

    /// Every folder is a checkout of github.com/o/r on its own branch, `lane/<folder name>`.
    private static let git: AgentChatPullRequestReader.GitRunner = { arguments, folder in
        let name = URL(fileURLWithPath: folder).lastPathComponent
        if arguments.first == "symbolic-ref" { return "lane/\(name)\n" }
        return "remote.origin.url\nhttps://github.com/o/r.git\u{0}branch.lane/\(name).remote\norigin\u{0}"
            + "branch.lane/\(name).merge\nrefs/heads/lane/\(name)\u{0}"
    }

    private static func reader(_ calls: AgentChatPullRequestReader.Calls) -> AgentChatPullRequestReader {
        var reader = AgentChatPullRequestReader(gh: "/nonexistent/gh")
        reader.runner = gh
        reader.gitRunner = git
        reader.calls = calls
        return reader
    }

    /// The before-and-after: one sidebar refresh of 40 folders and 10 pull request links. Before,
    /// 40 `gh pr view` and one batched read: 41 calls on the login. After: one branch find and one
    /// read for the folders, one read for the links: 3.
    @Test func fortyFoldersAndTenLinksTakeThreeCallsNotFortyOne() async {
        let folders = (1...40).map { "/src/lanes/l\($0)" }
        let urls = (101...110).map { "https://github.com/o/r/pull/\($0)" }

        let before = AgentChatPullRequestReader.Calls()
        let old = Self.reader(before)
        for folder in folders { _ = await old.read(in: folder) }
        _ = await old.read(urls: urls)
        #expect(before.counts.total == 41)

        let after = AgentChatPullRequestReader.Calls()
        let new = Self.reader(after)
        let answers = await new.read(folders: folders)
        _ = await new.read(urls: urls)
        #expect(after.counts == .init(reads: 2, probes: 0, views: 0, diffs: 0, branches: 1))
        #expect(after.counts.total == 3)
        #expect(answers.count == 40)
        #expect(answers["/src/lanes/l1"]??.number == 1)
        #expect(answers["/src/lanes/l40"]??.number == 40)
    }

    /// A folder git cannot place on one github.com repository is read with its own `gh pr view`,
    /// as before.
    @Test func aFolderGitCannotPlaceFallsBackToItsOwnView() async {
        let calls = AgentChatPullRequestReader.Calls()
        var reader = Self.reader(calls)
        reader.gitRunner = { _, _ in nil }
        let answers = await reader.read(folders: ["/not/a/repository"])
        #expect(calls.counts == .init(reads: 0, probes: 0, views: 1, diffs: 0, branches: 0))
        #expect(answers["/not/a/repository"]??.number == 1)
    }

    /// The base and head as gh resolves them: the only github.com remote, or the one `gh repo
    /// set-default` marked; the merge ref's branch, owner-prefixed when it tracks a fork.
    @Test func theHeadIsReadAsGitHubCLIResolvesIt() {
        let single = "remote.origin.url\ngit@github.com:o/r.git\u{0}"
        #expect(AgentChatPullRequestReader.folderHead(branch: "feat", config: single)
            == .init(owner: "o", name: "r", head: "feat"))

        let fork = "remote.origin.url\nhttps://github.com/me/r\u{0}remote.upstream.url\nhttps://github.com/o/r.git\u{0}"
            + "remote.upstream.gh-resolved\nbase\u{0}branch.feat.remote\norigin\u{0}branch.feat.merge\nrefs/heads/my-feat\u{0}"
        #expect(AgentChatPullRequestReader.folderHead(branch: "feat", config: fork)
            == .init(owner: "o", name: "r", head: "me:my-feat"))

        // Two remotes, none marked: gh asks GitHub which is the base; so does its own view.
        let ambiguous = "remote.origin.url\nhttps://github.com/me/r\u{0}remote.upstream.url\nhttps://github.com/o/r\u{0}"
        #expect(AgentChatPullRequestReader.folderHead(branch: "feat", config: ambiguous) == nil)

        let enterprise = "remote.origin.url\nhttps://ghe.example.com/o/r.git\u{0}"
        #expect(AgentChatPullRequestReader.folderHead(branch: "feat", config: enterprise) == nil)
    }

    /// The pick `gh pr view` makes: the open pull request of the folder's head, else the newest;
    /// a fork's same-named branch is not the folder's; on the default branch only an open one.
    @Test func thePullRequestIsPickedAsGitHubCLIPicksIt() {
        let heads: [AgentChatPullRequestReader.FolderHead] = [
            .init(owner: "o", name: "r", head: "feat"), .init(owner: "o", name: "r", head: "main"), .init(owner: "o", name: "r", head: "gone"),
        ]
        let answer = """
            {"data":{
             "p0":{"defaultBranchRef":{"name":"main"},"pullRequests":{"nodes":[
               {"url":"https://github.com/o/r/pull/9","state":"OPEN","headRefName":"feat","isCrossRepository":true,"headRepositoryOwner":{"login":"x"}},
               {"url":"https://github.com/o/r/pull/8","state":"MERGED","headRefName":"feat","isCrossRepository":false,"headRepositoryOwner":{"login":"o"}},
               {"url":"https://github.com/o/r/pull/7","state":"OPEN","headRefName":"feat","isCrossRepository":false,"headRepositoryOwner":{"login":"o"}}]}},
             "p1":{"defaultBranchRef":{"name":"main"},"pullRequests":{"nodes":[
               {"url":"https://github.com/o/r/pull/5","state":"MERGED","headRefName":"main","isCrossRepository":false,"headRepositoryOwner":{"login":"o"}}]}},
             "p2":{"defaultBranchRef":{"name":"main"},"pullRequests":{"nodes":[]}}}}
            """
        let urls = AgentChatPullRequestReader.pullRequestURLs(fromGraphQL: Data(answer.utf8), heads, folders: ["a", "b", "c"])
        #expect(urls == ["a": "https://github.com/o/r/pull/7", "b": "", "c": ""])
    }

    /// Branch names go in as GraphQL variables, never into the query text.
    @Test func branchNamesAreVariables() {
        let query = AgentChatPullRequestReader.branchQuery([.init(owner: "o", name: "r", head: "x\"y")])
        #expect(query.hasPrefix("query($b0: String!)"))
        #expect(!query.contains("x\"y"))
    }
}
