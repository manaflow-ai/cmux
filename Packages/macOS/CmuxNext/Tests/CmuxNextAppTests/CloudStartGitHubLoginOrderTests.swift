@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextCloud
import Foundation
import Testing

/// A project-less Cloud start (a home chat) waited for the whole carry of the person's GitHub login before
/// anything else, up to its 25 s deadline: Swift evaluated `cloneRepository`'s `gitHubLogin:` argument even when
/// there was nothing to clone. A start that clones carries it first (the clone reads it); one that does not carries it
/// beside the open, awaited only before the first turn.
@Suite
@MainActor
struct CloudStartGitHubLoginOrderTests {
    private static func params(_ extra: [String: Any]) -> [String: Any] {
        ["task": "t", "harness": "claude", "key": UUID().uuidString].merging(extra) { $1 }
    }

    @Test func onlyAStartThatClonesCarriesTheLoginBeforeItsClone() throws {
        let repository = try #require(AgentPaneCloudStart(params: Self.params(["cwd": "github:acme/api"])))
        #expect(CloudStartChat.carriesGitHubLoginBeforeClone(repository))
        let home = try #require(AgentPaneCloudStart(params: Self.params(["home": true])))
        #expect(!CloudStartChat.carriesGitHubLoginBeforeClone(home))
        let plain = try #require(AgentPaneCloudStart(params: Self.params([:])))
        #expect(!CloudStartChat.carriesGitHubLoginBeforeClone(plain))
    }
}
