import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
import CmuxNextAgentPane
import Foundation
import Testing

/// A sidebar row reads a pull request's answer through its chats' lanes (the Red CI of its chip): an answer that
/// lands, changes or goes names the sessions asking for it, and the same answer read again (every recheck) nothing.
@MainActor @Suite(.serialized) struct SidebarPullRequestStoreRowChangesTests {
    static let url = "https://github.com/o/r/pull/7"

    static func lane(_ id: String, cwd: String? = nil, pullRequests: [String] = []) -> AgentActivityLane {
        AgentActivityLane(id: id, name: id, title: "Agent", peer: nil, parent: nil, state: .idle,
                          since: Date(timeIntervalSince1970: 1_000), error: nil, harness: "claude", cwd: cwd, pullRequests: pullRequests)
    }

    static func answer(title: String) -> String {
        """
        {"data":{"p0":{"issueOrPullRequest":{"url":"\(url)","number":7,"title":"\(title)","state":"OPEN","isDraft":false,"mergeable":"MERGEABLE",
         "createdAt":"2026-10-01T00:00:00Z","mergedAt":null,"additions":1,"deletions":1,"commits":{"nodes":[]}}}}}
        """
    }

    /// A fake `gh` in a fresh folder: `graphql` prints the folder's `answer.json`; each call appends a line to `<gh>.calls`.
    static func fakeGitHub(answer: String) throws -> String {
        let base = FileManager.default.temporaryDirectory.appending(path: "sidebar-pr-rows-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        let gh = base + "/gh"
        try answer.write(toFile: base + "/answer.json", atomically: true, encoding: .utf8)
        let script = """
            #!/bin/sh
            echo "$*" >> "$0.calls"
            case "$*" in *graphql*) cat "$(dirname "$0")/answer.json"; exit 0;; esac
            exit 1
            """
        try script.write(toFile: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh)
        return gh
    }

    static func calls(_ gh: String) -> Int {
        ((try? String(contentsOfFile: gh + ".calls", encoding: .utf8)) ?? "").split(separator: "\n").count
    }

    static func waitUntil(_ done: () -> Bool) async throws {
        for _ in 0..<250 where !done() { try await Task.sleep(for: .milliseconds(20)) }
    }

    @Test func anAnswerNamesTheSessionsAskingAndTheSameAnswerReadAgainNothing() async throws {
        let probe = RowChangesProbe(), lanes = AgentLaneStore(rows: probe.rows)
        lanes.lanes = ["opened": Self.lane("opened", pullRequests: [Self.url]), "elsewhere": Self.lane("elsewhere", cwd: "/src/other")]
        let gh = try Self.fakeGitHub(answer: Self.answer(title: "Going"))
        let store = SidebarPullRequestStore(reader: AgentChatPullRequestReader(gh: gh), freshness: .zero, lanes: lanes)
        defer { store.stop() }
        probe.took {}

        // The answer lands: the one session that opened the pull request.
        store.refresh([Self.url])
        try await Self.waitUntil { store.answers[Self.url] != nil }
        #expect(store.answers[Self.url]?.title == "Going")
        #expect(probe.reports == [["session:opened"]])

        // Read again, the same answer: nothing is written and nothing named.
        probe.took {}
        let read = Self.calls(gh)
        store.refresh([Self.url])
        try await Self.waitUntil { Self.calls(gh) > read }
        try await Task.sleep(for: .milliseconds(200))
        #expect(Self.calls(gh) > read, "fixture: the answer was not read again")
        #expect(probe.reports.isEmpty && probe.alls.isEmpty)

        // Read again, another answer.
        try Self.answer(title: "Gone on").write(toFile: (gh as NSString).deletingLastPathComponent + "/answer.json", atomically: true, encoding: .utf8)
        store.refresh([Self.url])
        try await Self.waitUntil { store.answers[Self.url]?.title == "Gone on" }
        #expect(probe.reports == [["session:opened"]])

        // The tree no longer shows it: its answer goes, once.
        #expect(probe.took { store.refresh([]) } == ["session:opened"])
        #expect(store.answers.isEmpty)
        #expect(probe.took { store.refresh([]) }.isEmpty)
    }
}
