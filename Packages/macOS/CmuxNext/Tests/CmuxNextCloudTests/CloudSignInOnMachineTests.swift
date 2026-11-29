@testable import CmuxNextCloud
import Foundation
import Testing

/// Kosher checklist row 3 (cmuxterm-hq `docs/findings/2026-11-29-autocloud-subscription-login-terms.md`):
/// with `CMUX_CLOUD_SIGN_IN_ON_VM` on, this Mac's acpmux refuses a subscription connection's credential
/// with `connections.sign_in_on_machine`, and the start, prewarm and move go with no credential, so the
/// machine's own sign-in card runs the agent's login there. Leo: "user signs in their stuff to one little
/// vm or something to authenticate".
@MainActor
struct CloudSignInOnMachineTests {
    private static let signInOnMachine = CloudAgentCredentials.Failure.refused(reason: "connections.sign_in_on_machine")

    @Test func theRefusalReadsAsSignInOnMachineAndNothingElseDoes() {
        #expect(Self.signInOnMachine.signsInOnMachine)
        #expect(!CloudAgentCredentials.Failure.refused(reason: "connections.move_unsupported").signsInOnMachine)
        #expect(!CloudAgentCredentials.Failure.unavailable(connection: "claude-token").signsInOnMachine)
    }

    @Test func aChosenClaudeSetupTokenStartsAndMovesWithNoCredential() async throws {
        var asked: [String] = []
        let credentials = CloudAgentCredentials(machineIdentity: "mac") { id in
            asked.append(id)
            throw Self.signInOnMachine
        }
        credentials.use(choice: .connection(id: "claude-token", family: "claude"), chat: "tab-1", machine: "m1")
        #expect(try await credentials.launchCredential(chat: "tab-1", machine: "m1", harness: "claude") == nil)
        #expect(try await credentials.moveCredential(vmKind: "owner", chat: "tab-1", machine: "m1", harness: "claude") == nil)
        #expect(asked == ["claude-token", "claude-token"], "asked acpmux, which kept the token")
        let prewarm = try await credentials.launchCredential(for: .connection(id: "claude-token", family: "claude"), harness: "claude", model: nil)
        #expect(prewarm == nil)
    }

    @Test func aPickedChatGPTPlanStartsAndMovesWithNoCredential() async throws {
        let credentials = CloudAgentCredentials(machineIdentity: "mac") { _ in throw Self.signInOnMachine }
        credentials.setup = CloudSetup(read: {
            .init(personal: [.init(id: "chatgpt", families: ["codex"], servesCloud: true, kind: CloudAgentCredential.chatGPTPlan)], organization: nil)
        })
        #expect(try await credentials.launchCredential(chat: "tab", machine: "guest", harness: "codex") == nil)
        #expect(try await credentials.moveCredential(vmKind: "owner", chat: "tab", machine: "guest", harness: "codex") == nil)
    }

    @Test func anyOtherRefusalStillRefusesTheStart() async {
        let refused = CloudAgentCredentials.Failure.refused(reason: "connections.signed_out")
        let credentials = CloudAgentCredentials { _ in throw refused }
        credentials.use(choice: .connection(id: "claude-token", family: "claude"), chat: "tab", machine: "m")
        await #expect(throws: refused) {
            try await credentials.launchCredential(chat: "tab", machine: "m", harness: "claude")
        }
    }
}
