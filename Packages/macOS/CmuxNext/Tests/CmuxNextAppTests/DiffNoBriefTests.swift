import CmuxNextAgentPane
import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing
@testable import CmuxNextApp
@testable import CmuxNextDiff

/// The diff tab draws no Brief row (cmux#76243): even a tab a chat opened, on this Mac, offers the
/// page no `cmux.diff.brief` op and no `payload.reviewBrief`, and answers the op as unknown, so a
/// page from an older build that still asks draws nothing.
@MainActor
@Suite(.serialized)
struct DiffNoBriefTests {
    final class Git: DiffGitRunning {
        func status(_ repository: String) async throws(AgentPaneGitFailure) -> JSONValue { ["root": .string(repository)] }
        func diff(_ repository: String, scope: AgentPaneGitScope, includePatch: Bool) async throws(AgentPaneGitFailure) -> JSONValue { ["files": []] }
        func write(_ request: AgentPaneGitWrite, in repository: String) async throws(AgentPaneGitFailure) -> JSONValue { [:] }
        func stage(_ request: AgentPaneGitStage, in repository: String) async -> String? { nil }
    }

    static let repository = "/Users/dev/uploader"

    @Test func aChatsTabServesNoBrief() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "diff-no-brief-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let grant = try DiffSessionGrant.create(root: root, repository: Self.repository)
        defer { grant.remove(); try? FileManager.default.removeItem(at: root) }
        let config: JSONValue = ["payload": ["repoRoot": .string(Self.repository)], "ops": []]
        let provider = DiffPageProvider(ready: Task { DiffTabReady(grant: grant, config: config) }, sidecar: nil, languages: nil, git: Git())
        // The chat that opened the tab runs on this Mac: the case that used to advertise a brief.
        let chat = DiffTabChat.of(session: "chat-1", hostSends: false, isLocal: true, replies: AcpmuxReplySender(),
                                  environment: nil)
        #expect(chat != nil)
        provider.chat = { chat }
        let page = PageCallContext(page: "cmux.diff")

        let served = try await provider.call("cmux.diff.config", params: [:], context: page)
        #expect(served["ops"]?.arrayValue?.contains("cmux.diff.brief") != true)
        #expect(served["payload"]?["reviewBrief"] == nil)
        await #expect(throws: PageError.self) {
            _ = try await provider.call("cmux.diff.brief", params: ["repoRoot": .string(Self.repository)], context: page)
        }
        await provider.close()
    }
}
