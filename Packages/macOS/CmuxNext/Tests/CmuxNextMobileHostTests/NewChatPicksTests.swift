import CmuxNextAgentPane
@testable import CmuxNextMobileHost
import Testing

/// The agent and model this Mac picked last for a new chat, as the iPhone host hands them to
/// acpmux (`_acpmux/new_chat_picks_set`), so a phone's New Agent Chat starts where this Mac's does.
struct NewChatPicksTests {
    @Test func paramsCarryTheLastAgentTheGlobalPickAndTheNewestFolders() throws {
        var picks = AgentPaneLastPicks()
        for index in 0..<(AgentPaneLastPicks.maxFolders + 3) {
            picks.record(.init(harness: "codex", model: "gpt-5.5"), folder: "/work/\(index)")
        }
        picks.record(.init(harness: "claude", model: "claude-opus-5-5"), folder: "/work/last")
        let params = NewChatPicks(lastAgent: "claude", picks: picks).params
        #expect(params["lastAgent"] as? String == "claude")
        #expect(params["global"] as? [String: String] == ["harness": "claude", "model": "claude-opus-5-5"])
        let folders = try #require(params["folders"] as? [[String: String]])
        #expect(folders.count == AgentPaneLastPicks.maxFolders)
        #expect(folders.last == ["folder": "/work/last", "harness": "claude", "model": "claude-opus-5-5"])
    }

    /// Each harness's own last model rides along (cmux#74125): a phone's chat on Claude Code starts on the
    /// model last picked on it, also after Antigravity was picked since.
    @Test func paramsCarryEachHarnesssLastModel() throws {
        var picks = AgentPaneLastPicks()
        picks.record(.init(harness: "claude", model: "claude-opus-5-5"), folder: nil)
        picks.recordHarness(.init(harness: "agy", model: "gemini-4-pro"))
        let params = NewChatPicks(picks: picks).params
        #expect(params["harnesses"] as? [[String: String]] == [
            ["harness": "claude", "model": "claude-opus-5-5"],
            ["harness": "agy", "model": "gemini-4-pro"],
        ])
        #expect(!NewChatPicks(picks: AgentPaneLastPicks(harnesses: [.init(harness: "agy", model: "gemini-4-pro")])).isEmpty)
    }

    /// The folder of the chat last started here and This Mac's mode per agent ride along, so a phone's New
    /// Agent Chat opens in that folder and mode; Cloud's modes stay off the phone's This Mac start.
    @Test func paramsCarryTheLastStartedFolderAndThisMacsModes() throws {
        var picks = AgentPaneLastPicks()
        _ = picks.record(AgentPaneRememberedPick.NewChatMode(bucket: "local", harness: "claude", mode: "bypassPermissions"))
        _ = picks.record(AgentPaneRememberedPick.NewChatMode(bucket: "cloud", harness: "claude", mode: "auto"))
        let params = NewChatPicks(picks: picks, startedFolder: "/Users/me/cmuxterm-hq").params
        #expect(params["startedFolder"] as? String == "/Users/me/cmuxterm-hq")
        #expect(params["modes"] as? [[String: String]] == [["harness": "claude", "mode": "bypassPermissions"]])
        #expect(!NewChatPicks(startedFolder: "/Users/me/cmuxterm-hq").isEmpty)
        #expect(NewChatPicks().params["startedFolder"] == nil && NewChatPicks().params["modes"] == nil)
    }

    @Test func nothingPickedIsEmpty() {
        #expect(NewChatPicks().isEmpty)
        #expect(NewChatPicks(picks: AgentPaneLastPicks()).isEmpty)
        #expect(!NewChatPicks(lastAgent: "codex").isEmpty)
        #expect(NewChatPicks(lastAgent: "codex").params["global"] == nil)
    }
}
