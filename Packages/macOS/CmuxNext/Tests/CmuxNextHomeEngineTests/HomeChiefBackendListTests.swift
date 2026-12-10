@testable import CmuxNextHomeEngine
import CmuxNextSettings
import Testing

/// The popover's Harness menu is Settings > Chief's Backend menu (webviews `parseBackends`,
/// `ChiefBackendPicker.tsx`, `computeSetupHarnesses`): the same rows, names, filter and selection.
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

    /// Settings > Models with a Claude token, a Codex login and an Antigravity sign-in: the menu is
    /// Claude Code, Antigravity and Codex, as Settings > Chief shows it.
    @Test func onlyHarnessesWithASignedInConnectionStay() {
        let models: JSONValue = ["personal": ["connections": [
            ["kind": "claude-token", "provider": "anthropic", "families": ["claude"], "enabled": true, "signedIn": true],
            ["kind": "codex-login", "provider": "openai", "families": ["codex"], "enabled": true, "signedIn": true],
            ["kind": "native-login", "provider": "openai", "families": ["antigravity"], "enabled": true, "signedIn": true],
            ["kind": "api-key", "provider": "openrouter", "families": ["openrouter"], "enabled": false, "signedIn": true],
        ]]]
        let setUp = HomeChiefBackendList.setUp(models: models, harnesses: nil)
        #expect(setUp == ["claude", "codex", "antigravity"])
        let menu = HomeChiefBackendList.options(HomeChiefBackendList.parse(Self.listed), setUp: setUp, harness: nil)
        #expect(menu.rows.map(\.name) == ["Claude Code", "Antigravity", "Codex"])
        // No harness chosen: Claude Code is the one selected.
        #expect(menu.selected == "claude")
    }

    @Test func theChosenHarnessStaysEvenWhenNotSetUpOrListed() {
        let list = HomeChiefBackendList.parse(Self.listed)
        let opencode = HomeChiefBackendList.options(list, setUp: ["claude"], harness: "opencode")
        #expect(opencode.rows.map(\.id) == ["claude", "opencode"])
        #expect(opencode.selected == "opencode")
        let gone = HomeChiefBackendList.options(list, setUp: ["claude"], harness: "pi")
        #expect(gone.rows.map(\.id) == ["claude", "pi"])
        #expect(gone.rows.last?.name == "Pi")
    }

    @Test func nothingSetUpOrNothingLeftOffersEveryAvailableRow() {
        let list = HomeChiefBackendList.parse(Self.listed)
        let all = list.filter { $0.unavailable == nil }.map(\.id)
        #expect(HomeChiefBackendList.options(list, setUp: nil, harness: "default").rows.map(\.id) == all)
        #expect(HomeChiefBackendList.options(list, setUp: [], harness: nil).rows.map(\.id) == all)
        #expect(HomeChiefBackendList.options(list, setUp: ["kiro"], harness: nil).rows.map(\.id) == all)
    }

    /// Settings > Agents' rows count too when the page has read them: signed in, or installed and
    /// not signed out; a terminal harness or one with a problem never.
    @Test func harnessRowsAndAccountsCountAsSettingsReadsThem() {
        let harnesses: JSONValue = [
            "accounts": [["family": "github", "signedIn": true], ["family": "claude", "signedIn": false]],
            "harnesses": [
                ["id": "codex", "kind": "acp", "auth": "signedIn"],
                ["id": "gemini", "kind": "acp", "auth": "unknown", "version": "0.72.1"],
                ["id": "unii", "kind": "acp", "auth": "signedOut", "version": "2.0.0"],
                ["id": "cloud-v2", "kind": "acp", "auth": "signedIn", "problem": "printed no version"],
                ["id": "shell", "kind": "terminal", "auth": "signedIn"],
            ],
        ]
        #expect(HomeChiefBackendList.setUp(models: nil, harnesses: harnesses) == ["github", "codex", "gemini"])
    }

    /// A person's own Claude Code profile (`claude-sr2`, the team's gateway) has no model connection: its
    /// health row (`_acpmux/harness/health`) keeps it in the menu, as Settings > Chief shows it.
    @Test func aProfileWithOnlyAnInstallStaysInTheMenu() {
        let listed: JSONValue = ["defaultHarness": "claude", "harnesses": [
            "claude": ["family": "claude", "kind": "claude-stdio"],
            "claude-sr2": ["family": "claude-sr2", "kind": "claude-stdio"],
            "codex": ["family": "codex"],
        ]]
        let models: JSONValue = ["personal": ["connections": [
            ["kind": "claude-token", "provider": "anthropic", "families": ["claude"], "enabled": true, "signedIn": true],
        ]]]
        let health: JSONValue = ["harnesses": [
            ["id": "claude-sr2", "program": "sr2", "version": "2.1.0", "auth": "unknown", "outdated": false],
        ]]
        let list = HomeChiefBackendList.parse(listed)
        let connectionsOnly = HomeChiefBackendList.options(list, setUp: HomeChiefBackendList.setUp(models: models, harnesses: nil), harness: nil)
        #expect(!connectionsOnly.rows.map(\.id).contains("claude-sr2"))
        let menu = HomeChiefBackendList.options(list, setUp: HomeChiefBackendList.setUp(models: models, harnesses: health), harness: nil)
        #expect(menu.rows.map(\.id) == ["claude", "claude-sr2"])
    }
}
