@testable import CmuxNextAgentPane
import CmuxNextSettings
import Foundation
import Testing

/// A chat page's `chat.startPick` (webviews chatStartPick.ts): what Cmd-D and Cmd-Shift-D from the chat start their New
/// Tab page as (``AgentPaneNewTab/startAs``), kept by the chat's tab and never as the remembered last pick.
@MainActor @Suite struct AgentChatStartPickTests {
    @Test func thePagesParamsAreReadWithinTheAppsBounds() throws {
        let cloud = AgentChatStartPick(params: ["harness": "codex", "model": "gpt-6.2-sol", "effort": "xhigh", "place": "cloud"])
        #expect(cloud == AgentChatStartPick(harness: "codex", model: "gpt-6.2-sol", effort: "xhigh", place: .cloud))
        #expect(AgentChatStartPick(params: ["harness": "codex", "place": "machine", "peer": "studio"])
            == AgentChatStartPick(harness: "codex", place: .machine, peer: "studio"))
        #expect(AgentChatStartPick(params: ["harness": "codex", "place": "machine"]) == AgentChatStartPick(harness: "codex"),
                "a machine names its peer")
        #expect(AgentChatStartPick(params: ["harness": .string(String(repeating: "x", count: 200))]) == nil)
        #expect(AgentChatStartPick(params: [:]) == nil)
    }

    @Test func eachTabKeepsItsLastPickAndAForgetDropsIt() {
        let picks = AgentChatStartPicks()
        picks.note(AgentChatStartPick(harness: "claude"), tab: "a")
        picks.note(AgentChatStartPick(harness: "codex"), tab: "a")
        picks.note(AgentChatStartPick(harness: "pi"), tab: "b")
        #expect(picks.pick(for: "a")?.harness == "codex")
        picks.note(nil, tab: "a")
        #expect(picks.pick(for: "a") == nil)
        #expect(picks.pick(for: "b")?.harness == "pi")
        for index in 0...AgentChatStartPicks.limit { picks.note(AgentChatStartPick(harness: "h\(index)"), tab: "t\(index)") }
        #expect(picks.pick(for: "b") == nil, "the oldest note goes past the limit")
    }

    @Test func theSplitsPageCarriesItInItsOwnPart() throws {
        var page = AgentPaneNewTab(kind: .agent)
        page.startAs = AgentChatStartPick(harness: "codex", model: "gpt-6.2-sol", place: .cloud)
        let own = try #require(page.ownTree?["startAs"] as? [String: Any])
        #expect(own["harness"] as? String == "codex")
        #expect(own["place"] as? String == "cloud")
        #expect(AgentPaneNewTab(kind: .agent).ownTree?["startAs"] == nil, "Cmd-N's and Cmd-T's pages carry none")
    }
}
