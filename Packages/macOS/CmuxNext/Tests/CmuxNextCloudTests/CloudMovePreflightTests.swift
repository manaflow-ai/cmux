@testable import CmuxNextCloud
import Foundation
import Testing

/// A Move to Cloud picks the login it carries by the chat's agent, and a Codex chat with no ChatGPT login for Cloud asks
/// for the sign-in: a chat started from the CLI records no harness on its tab, which read as Claude, so a Codex chat
/// carried a Claude login the machine refused (2026-12-05).
@MainActor
@Suite
struct CloudMovePreflightTests {
    @Test func theChatsAgentComesBeforeTheTabsRecord() {
        #expect(CloudMoveCLI.Preflight(agent: "codex").harness("claude") == "codex")
        #expect(CloudMoveCLI.Preflight(agent: "codex").harness(nil) == "codex")
        #expect(CloudMoveCLI.Preflight(agent: "").harness("codex") == "codex")
        #expect(CloudMoveCLI.Preflight().harness("codex") == "codex")
        #expect(CloudMoveCLI.Preflight().harness(nil) == nil)
    }

    /// A Claude chat, a guest move or a ChatGPT login that serves Cloud moves as before.
    @Test func aCodexMoveWithNoChatGPTLoginForCloudAsksForTheSignIn() async throws {
        let credentials = CloudAgentCredentials(machineIdentity: "mac") { _ in Data("{}".utf8) }
        var personal: [CloudSetup.Connection] = [.init(id: "chatgpt-local", families: ["codex"], servesCloud: false, kind: "chatgpt")]
        credentials.setup = CloudSetup(read: { .init(personal: personal, organization: nil) })

        let refusal = try #require(await credentials.moveSignIn(vmKind: "owner", harness: "codex"))
        #expect(refusal.family == "codex" && refusal.localLogin, "this Mac's own Codex login is named, so Settings opens")
        #expect(await credentials.moveSignIn(vmKind: "guest", harness: "codex") == nil)
        #expect(await credentials.moveSignIn(vmKind: "owner", harness: "claude") == nil)
        #expect(await credentials.moveSignIn(vmKind: "owner", harness: nil) == nil)

        personal = [.init(id: "chatgpt", families: ["codex"], servesCloud: true, kind: "chatgpt")]
        credentials.setup?.connectionsChanged()
        #expect(await credentials.moveSignIn(vmKind: "owner", harness: "codex") == nil)
    }
}
