import Foundation
import Testing
@testable import CmuxNextAgentPane
@testable import CmuxNextDaemon

/// cmux#86971: Full access on an SSH machine is the person's local grant, proved to that
/// machine's acpmux with the person key, never a field a client of that machine's daemon sends.
@Suite struct AgentRemoteFullAccessTests {
    /// acpmux's own test key and payload (`policy_grant_tests.rs` `the_wire_payload_is_fixed`).
    private static let key = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

    @Test func thePolicyProofIsTheBytesAcpmuxChecks() throws {
        let key = try #require(AcpmuxSecretKey(hex: Self.key))
        #expect(key.policyProof(instance: "inst", session: "s1", policy: "approve-edits", nonce: "n1")
            == "fdd2f4135b8eb902f4adadf82d2d3664a8265b1957af5fab52fb89f17e7ca527")
    }

    @Test func noProofWithoutTheGrantForThatVeryDaemonRun() throws {
        let keys = AcpmuxRemotePersonKeys()
        keys.bind(machine: "devbox", instance: "run-a", key: try #require(AcpmuxSecretKey(hex: Self.key)))
        let prove = { (instance: String) in
            keys.policyProof(machine: "devbox", instance: instance, session: "s1", policy: "approve-all", nonce: "n1")
        }
        // Keyed, not granted: the key proves allows, never a raise.
        #expect(prove("run-a") == nil)
        #expect(AgentRemoteFullAccessRaise(machine: "devbox", session: "s1", keys: keys) == nil)
        #expect(keys.grantFullAccess(machine: "devbox", instance: "run-a"))
        #expect(prove("run-a") != nil)
        // A challenge naming another run (a restart, or a daemon that names this one) gets none.
        #expect(prove("run-b") == nil)
        #expect(keys.policyProof(machine: "other", instance: "run-a", session: "s1", policy: "approve-all", nonce: "n1") == nil)
        #expect(AgentRemoteFullAccessRaise(machine: "devbox", session: "s1", keys: keys) != nil)
        // A new key for the machine (its daemon restarted) ends the grant.
        keys.bind(machine: "devbox", instance: "run-b", key: try #require(AcpmuxSecretKey(hex: Self.key)))
        #expect(prove("run-b") == nil)
        #expect(AgentRemoteFullAccessRaise(machine: "devbox", session: "s1", keys: keys) == nil)
    }

    @Test func aGrantNeedsTheLocalAuthentication() async throws {
        let keys = AcpmuxRemotePersonKeys()
        keys.bind(machine: "devbox", instance: "run-a", key: try #require(AcpmuxSecretKey(hex: Self.key)))
        let refused = await keys.authenticateAndGrantFullAccess(machine: "devbox", authenticate: { false }, restart: { true })
        #expect(!refused)
        #expect(!keys.fullAccess(machine: "devbox"))
        let granted = await keys.authenticateAndGrantFullAccess(machine: "devbox", authenticate: { true }, restart: { true })
        #expect(granted)
        #expect(keys.fullAccess(machine: "devbox"))
    }

    @Test func theDaemonsAnswerIsAppliedOrAChallenge() throws {
        let applied = Data(#"{"applied":true}"#.utf8)
        #expect(try AgentSessionPolicyRaise.answer(of: applied) == .applied)
        let challenge = Data(#"{"applied":false,"challenge":{"sessionId":"s1","personInstance":"run-a","nonce":"n1"}}"#.utf8)
        #expect(try AgentSessionPolicyRaise.answer(of: challenge) == .challenge(session: "s1", instance: "run-a", nonce: "n1"))
        #expect(throws: AgentSessionAttachError.self) { try AgentSessionPolicyRaise.answer(of: Data(#"{"applied":false}"#.utf8)) }
    }
}
