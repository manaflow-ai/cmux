import Foundation
import Testing
@testable import CmuxNextAgentPane

private actor AccountNoHost: AgentPaneHostProviding {
    func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
}

@Suite(.serialized)
@MainActor
struct AgentPaneAddAccountTests {
    private let params: [String: String] = ["id": "work", "kind": "direct-subscription", "family": "claude", "name": "Work login", "accountHome": "/tmp/account-work"]

    @Test func decodesTypedRequestWithoutLoggingAccountDetails() {
        let request = AgentPaneRequest(body: ["method": "account.add", "params": params])
        #expect(request.description == "addAccount")
        #expect(!String(reflecting: request).contains("account-work"))
        #expect(AgentPaneRequest(body: ["method": "account.add", "params": params.merging(["replace": "true"]) { _, value in value }]).description == "unsupported")
        #expect(AgentPaneRequest(body: ["method": "account.add", "params": ["id": "work", "kind": 1]]).description == "unsupported")
        #expect(AgentPaneRequest(body: ["method": "account.add", "params": params.filter { $0.key != "family" }]).description == "unsupported")
    }

}
