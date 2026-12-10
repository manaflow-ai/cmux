import CmuxNextAgentPane
import CmuxNextDaemonService
import Foundation
import Testing

/// ``CloudPlatformAccess``: the composer's and Settings' Cloud environment and vault calls refuse, with nothing sent and
/// no install token read, while Cloud is off or the person is signed out, or before the daemon or platform is known.
@MainActor @Suite
struct CloudPlatformAccessTests {
    private final class Reads { var tokens = 0 }

    private func access(allowed: Bool, reads: Reads) -> CloudPlatformAccess {
        CloudPlatformAccess(allowed: { allowed }, connection: { nil }, platform: { URL(string: "https://platform.test") },
                            accessToken: { _ in reads.tokens += 1; return "token" }, selectTeam: { _ in })
    }

    @Test func environmentTeamSelectsTokenScopeWithoutBecomingAnEnvironmentField() throws {
        let request = try #require(AgentPaneCloudEnvironmentRequest(
            method: "cloud.environment.get", params: ["team": "team_design", "id": "env_1"]
        ))
        #expect(request.team == "team_design")
        #expect(request.params == .object(["id": .string("env_1")]))
    }

    @Test func environmentRequestsKeepTheActiveTeamWhenNoOverrideIsGiven() throws {
        let request = try #require(AgentPaneCloudEnvironmentRequest(method: "cloud.environment.list", params: nil))
        #expect(request.team == nil)
        #expect(AgentPaneCloudEnvironmentRequest(method: "cloud.environment.list", params: ["team": false]) == nil)
    }

    @Test func signedOutRefusesAnEnvironmentRequestWithoutReadingTheToken() async throws {
        let reads = Reads()
        let request = try #require(AgentPaneCloudEnvironmentRequest(method: "cloud.environment.list", params: [:]))
        let reply = await access(allowed: false, reads: reads).run(request)
        #expect(reply["ok"] as? Bool == false)
        #expect((reply["error"] as? [String: Any])?["code"] as? String == "cloud_disabled")
        #expect(reads.tokens == 0)
    }

    @Test func noDaemonRefusesAnEnvironmentRequestWithoutReadingTheToken() async throws {
        let reads = Reads()
        let request = try #require(AgentPaneCloudEnvironmentRequest(method: "cloud.environment.list", params: [:]))
        let reply = await access(allowed: true, reads: reads).run(request)
        #expect((reply["error"] as? [String: Any])?["code"] as? String == "cloud_disabled")
        #expect(reads.tokens == 0)
    }

    @Test func signedOutVaultIsUnavailableAndRefusesWrites() async throws {
        let reads = Reads()
        let vault = access(allowed: false, reads: reads).vault()
        let state = try JSONSerialization.jsonObject(with: await vault.state()) as? [String: Any]
        #expect(state?["available"] as? Bool == false)
        let write = try JSONSerialization.jsonObject(with: await vault.run(Data(#"{"action":"set","params":{}}"#.utf8))) as? [String: Any]
        #expect(write?["code"] as? String == "cloud_disabled")
        #expect(reads.tokens == 0)
    }

    @Test func noDaemonVaultWriteFailsWithoutReadingTheToken() async throws {
        let reads = Reads()
        let vault = access(allowed: true, reads: reads).vault()
        let write = try JSONSerialization.jsonObject(with: await vault.run(Data(#"{"action":"set","params":{}}"#.utf8))) as? [String: Any]
        #expect(write?["code"] as? String == "vault.unavailable")
        #expect(reads.tokens == 0)
    }
}
