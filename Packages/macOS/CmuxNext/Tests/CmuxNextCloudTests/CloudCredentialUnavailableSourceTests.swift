@testable import CmuxNextCloud
import Foundation
import Testing

/// A credential `.unavailable` names which read failed (goal cloud-errors-self-recover).
@MainActor
@Suite
struct CloudCredentialUnavailableSourceTests {
    /// cloud-errors-self-recover: the refusal names which read failed, so a Cloud start's error says
    /// `credential.unavailable: instance_mismatch` rather than only "temporarily unavailable".
    @Test func anInstanceMismatchNamesItsSource() async throws {
        let id = "saved-key"
        var current = UUID().uuidString
        let setup = CloudSetup(read: { .init(personal: [.init(id: id, families: ["claude"], credentialInstance: current)], organization: []) })
        let credentials = CloudAgentCredentials { _ in
            try JSONSerialization.data(withJSONObject: ["family": "claude", "kind": "api-key", "credential_instance": current, "env": ["ANTHROPIC_API_KEY": "fixture"]])
        }
        credentials.setup = setup
        let choice = await setup.choose(harness: "claude", model: nil, account: id)
        current = UUID().uuidString
        do {
            _ = try await credentials.launchCredential(for: choice, harness: "claude", model: nil)
            Issue.record("a replaced instance must refuse")
        } catch let failure as CloudAgentCredentials.Failure {
            #expect(failure.unavailableSource == CloudAgentCredentials.Failure.Source.instanceMismatch)
        }
        #expect(CloudAgentCredentials.Failure.unavailable(connection: id, source: "no_reply") == .unavailable(connection: id))
        #expect(CloudAgentCredentials.Failure.refused(reason: "x").unavailableSource == nil)
    }
    @Test func aStartErrorNamesTheSource() {
        #expect(CloudAgentCredentials.Failure.unavailable(connection: "c", source: "no_reply").namingSource("Down.") == "Down. (credential.unavailable: no_reply)")
        #expect(CloudAgentCredentials.Failure.refused(reason: "x").namingSource("Down.") == "Down.")
    }
}
