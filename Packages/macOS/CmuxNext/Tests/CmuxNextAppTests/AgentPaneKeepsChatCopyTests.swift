import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextControl
@testable import CmuxNextApp
import CmuxNextTabs
import Foundation
import Testing

/// Leo 2026-12-09: "is there a way to carry that over + have it be mildly interactable even as stuff
/// comes in?" A chat's page keeps its drawn copy and render seed at the quit and the next launch draws
/// them in its first frame. Since Cloud v1's removal (#76577) no pane was told whether its tab is
/// incognito, and a pane that is not told counts as incognito: every copy and seed was refused
/// ("refused" at the quit, "not-kept-here" at launch) and a relaunch drew no rows. The tab store
/// now tells each pane, as it asks, whether its tab is in an incognito window.
@MainActor @Suite(.serialized)
struct AgentPaneKeepsChatCopyTests {
    @Test func aChatOutsideIncognitoKeepsItsCopyAndAnIncognitoOneNone() async throws {
        let thisMac = AgentPaneRelaunchWakeTests.thisMac
        let records = [
            "tab_chat": AgentSessionRef(host: thisMac, hostName: "This Mac", session: "s-chat", harness: "claude"),
            "tab_secret": AgentSessionRef(host: thisMac, hostName: "This Mac", session: "s-secret", harness: "claude"),
        ]
        let file = FileManager.default.temporaryDirectory.appending(path: "keeps-chat-copy-\(UUID().uuidString)/wake.json")
        let tabs = AgentPaneRelaunchWakeTests.run(file: file, records: records)
        tabs.incognitoTab = { $0.key == "tab_secret" }
        let chat = try #require(tabs.view(for: "tab_chat"))
        let secret = try #require(tabs.view(for: "tab_secret"))
        #expect(chat.model.sendIsIncognito?() == false, "a chat outside incognito was taken as incognito: its copy and seed are refused")
        #expect(secret.model.sendIsIncognito?() == true, "an incognito chat would keep its copy")
        // A store the App did not wire keeps nothing, as before.
        tabs.incognitoTab = nil
        #expect(chat.model.sendIsIncognito?() == true)
    }
}
