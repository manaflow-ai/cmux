import Testing
@testable import CmuxNextAgentPane

/// A chat's Connect GitHub card (Leo, 2026-11-10: "Just as few hurdles to jump through as
/// possible"): the page runs `accounts.githubConnect` on the person's gesture with the failed call's
/// repository and the chat's link. A malformed repository or a link this build does not open is
/// dropped, never passed on to GitHub's return.
@MainActor
struct AgentPaneGitHubConnectActionTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    private func request(_ params: [String: Any]) -> AgentPaneRequest {
        var params = params
        params["id"] = "accounts.githubConnect"
        return AgentPaneRequest(body: ["method": "action.run", "params": params])
    }

    @Test func aMalformedRepositoryIsDroppedAndOnlyConnectCarriesOne() {
        let bad: [Any] = ["acme", "acme/web/extra", "-acme/web", "acme/..", "acme/.", "ac me/web", "acme/web?x=1", String(repeating: "a", count: 40) + "/web", 7]
        for bad in bad {
            #expect(request(["repo": bad]) == .runAction("accounts.githubConnect"), "\(bad)")
        }
        #expect(request(["repo": "acme-co/web.app_2"]) == .runAction("accounts.githubConnect", repo: "acme-co/web.app_2"))
        #expect(AgentPaneRequest(body: ["method": "action.run", "params": ["id": "palette.openCloudPane", "repo": "acme/web", "returnTo": "cmux://session/s"]])
            == .runAction("palette.openCloudPane"))
        #expect(request(["returnTo": String(repeating: "a", count: 513)]) == .runAction("accounts.githubConnect"))
    }
}
