@testable import CmuxNextHomeEngine
import CmuxNextSettings
import Foundation
import Testing

/// The popover's Harness menu is Settings > Chief's Backend menu (webviews `parseBackends`,
/// `ChiefBackendPicker.tsx`): the same rows, names, filter and selection.
@Suite struct HomeChiefBackendListTests {
    /// The `_acpmux/harnesses` answer of a Mac with every built-in harness installed.
    static let listed: JSONValue = [
        "defaultHarness": "claude",
        "harnesses": [
            "antigravity": ["family": "antigravity"],
            "chief": ["family": "chief"],
            "claude": ["family": "claude", "kind": "claude-stdio"],
            "cloud-v2": ["family": "cloud-v2"],
            "codex": ["family": "codex"],
            "codex-acp": ["family": "codex"],
            "codex-app-server": ["family": "codex"],
            "gemini": ["family": "gemini"],
            "github-copilot": ["family": "github-copilot"],
            "my-chief": ["family": "chief"],
            "opencode": ["family": "opencode"],
            "opencode-v2": ["family": "opencode-v2"],
            "openrouter": ["family": "openrouter"],
            "router": ["family": "router", "kind": "cmux-router"],
            "shell": ["family": "shell", "kind": "terminal"],
            "hidden": ["family": "hidden", "pickerHidden": true],
            "mine": ["family": "mine", "displayName": "My Agent", "unavailable": "not installed"],
        ],
    ]

    @Test func theListDropsInternalVariantsAndPutsTheDefaultFirst() {
        let rows = HomeChiefBackendList.parse(Self.listed)
        #expect(rows.map(\.id) == ["claude", "antigravity", "codex", "gemini", "github-copilot", "mine", "opencode", "openrouter"])
        #expect(rows.map(\.name) == ["Claude Code", "Antigravity", "Codex", "Gemini CLI", "GitHub Copilot", "My Agent", "OpenCode", "OpenRouter"])
        #expect(rows.first { $0.id == "mine" }?.unavailable == "not installed")
    }

    /// Every harness the person has shows, as in the model picker (#79893): their own profiles
    /// (claude-sr2, particle) and discovered ones no Settings > Models connection names (muse-code,
    /// unii). The answer and the menu are webviews' `chiefBackendList.fixture.json`, which
    /// `chiefBackendList.test.ts` checks against `parseBackends` and the model picker's
    /// `readMachineHarnesses`: a change to one list that the other lacks fails here or there.
    @Test func theMenuListsEveryHarnessTheModelPickerDoes() throws {
        let fixture = try Self.sharedFixture()
        let answer = try #require(fixture["answer"])
        let expected = try #require(fixture["chiefBackends"]?.arrayValue).compactMap(\.stringValue)
        let rows = HomeChiefBackendList.parse(answer)
        #expect(rows.map(\.id) == expected)
        #expect(rows.first { $0.id == "particle" }?.name == "Particle-1")
        let menu = HomeChiefBackendList.options(rows, harness: nil)
        #expect(menu.rows.map(\.id) == expected)
        #expect(menu.selected == "claude")
    }

    @Test func theChosenHarnessStaysEvenWhenNotListed() {
        let list = HomeChiefBackendList.parse(Self.listed)
        let opencode = HomeChiefBackendList.options(list, harness: "opencode")
        #expect(opencode.selected == "opencode")
        let gone = HomeChiefBackendList.options(list, harness: "pi")
        #expect(gone.rows.last?.id == "pi")
        #expect(gone.rows.last?.name == "Pi")
        #expect(gone.selected == "pi")
    }

    @Test func unavailableRowsGoUnlessChosenOrNothingElseIsLeft() {
        let list = HomeChiefBackendList.parse(Self.listed)
        let all = list.filter { $0.unavailable == nil }.map(\.id)
        #expect(HomeChiefBackendList.options(list, harness: "default").rows.map(\.id) == all)
        #expect(HomeChiefBackendList.options(list, harness: "mine").rows.map(\.id).contains("mine"))
        let broken = [HomeChiefBackendList.Backend(id: "mine", name: "My Agent", unavailable: "not installed")]
        #expect(HomeChiefBackendList.options(broken, harness: nil).rows.map(\.id) == ["mine"])
    }

    /// webviews/src/pages/home-channels/chiefBackendList.fixture.json, found above this file.
    static func sharedFixture() throws -> JSONValue {
        let path = "webviews/src/pages/home-channels/chiefBackendList.fixture.json"
        var root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path) {
            let parent = root.deletingLastPathComponent()
            try #require(parent.path != root.path, "no \(path) above \(#filePath)")
            root = parent
        }
        return try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: root.appendingPathComponent(path)))
    }
}
