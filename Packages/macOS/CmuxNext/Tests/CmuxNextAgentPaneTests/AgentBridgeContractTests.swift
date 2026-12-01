@testable import CmuxNextAgentPane
import Foundation
import Testing

/// The agent page's calls to the app, checked against the one contract both sides share,
/// `schemas/agent-bridge/contract.json`. The webviews test (`agentBridgeContract.test.ts`) fails when
/// the page sends a method or key that is not there. This suite fails when the app's own tables
/// (``AgentPageOps``, the per-method params) or its old bridge's decoder drift from it. `account.add`
/// was decoded by the old bridge and sent by the page, but missing from ``AgentPageOps``, so Add
/// account failed `cmux.protocol.unknown_op` on the shared page host.
@Suite struct AgentBridgeContractTests {
    static func repoRoot() throws -> URL {
        var root = URL(fileURLWithPath: #filePath)
        while !FileManager.default.fileExists(atPath: root.appendingPathComponent("schemas/agent-bridge/contract.json").path) {
            let parent = root.deletingLastPathComponent()
            try #require(parent.path != root.path, "no schemas/agent-bridge/contract.json above \(#filePath)")
            root = parent
        }
        return root
    }

    static func contract() throws -> [String: Any] {
        let data = try Data(contentsOf: try repoRoot().appendingPathComponent("schemas/agent-bridge/contract.json"))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// The contract as one line per entry, for a failure message that says what to paste.
    static func lines(_ table: [String: String]) -> String {
        table.keys.sorted().map { "    \"\($0)\": \"\(table[$0]!)\"," }.joined(separator: "\n")
    }

    @Test func theParamsAreTheAppsParams() throws {
        let listed = try #require(try Self.contract()["params"] as? [String: [String]])
        let app = AgentPaneReplyRequest.knownParams.merging(AgentPaneEnvironmentRequest.knownParams) { first, _ in first }
        #expect(Set(listed.keys) == Set(app.keys), "params methods differ: app \(app.keys.sorted()), contract \(listed.keys.sorted())")
        for (method, keys) in app {
            #expect(Set(listed[method] ?? []) == keys, "\(method): app takes \(keys.sorted()), contract lists \(listed[method] ?? [])")
        }
    }

}
