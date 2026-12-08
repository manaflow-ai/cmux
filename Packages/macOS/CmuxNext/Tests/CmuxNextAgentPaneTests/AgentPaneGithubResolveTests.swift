@testable import CmuxNextAgentPane
import Foundation
import Testing

/// `github.resolve`: the page asks which repositories have a bare id (acpmux `ids.resolve`).
struct AgentPaneGithubResolveTests {
    @Test func takesARunACommitOrANumberWithItsRepositories() {
        let run = AgentPaneReplyRequest(method: "github.resolve", params: [
            "kind": "run", "id": "47442234064", "repos": ["o/workspace", "manaflow-ai/cmux"],
        ])
        #expect(run == .resolveGithubId(kind: "run", id: "47442234064", repos: ["o/workspace", "manaflow-ai/cmux"]))
        #expect(run?.isPassive == true)
        #expect(AgentPaneReplyRequest(method: "github.resolve", params: ["kind": "commit", "id": "3a7bd3e", "repos": ["o/r"]]) != nil)
        #expect(AgentPaneReplyRequest(method: "github.resolve", params: ["kind": "number", "id": "12", "repos": ["o/r"]]) != nil)
    }

    @Test func refusesAnythingElse() {
        for params: [String: Any] in [
            ["kind": "user", "id": "1", "repos": ["o/r"]],
            ["kind": "run", "id": "12; rm", "repos": ["o/r"]],
            ["kind": "run", "id": "123456", "repos": []],
            ["kind": "run", "id": "123456", "repos": ["o/r/x"]],
            ["kind": "run", "id": "123456", "repos": Array(repeating: "o/r", count: 7)],
            ["kind": "run", "id": "123456"],
        ] {
            #expect(AgentPaneReplyRequest(method: "github.resolve", params: params) == nil)
        }
    }
}
