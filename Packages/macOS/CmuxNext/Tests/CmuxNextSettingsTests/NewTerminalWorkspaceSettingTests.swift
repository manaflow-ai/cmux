import CmuxNextSettings
import Testing

/// `newTerminal.opensWorkspace` decision rules: only a person's run on a New Terminal control
/// (`byPerson`, `allowsWorkspace`, not `byShortcut`) follows the setting and its Option toggle.
/// Shortcuts (such as Ctrl-`), New Tab actions, `remote.openTerminalHere`, and scripts always
/// stay in the current workspace.
struct NewTerminalWorkspaceSettingTests {
    private static func setting(_ json: JSONValue) -> Bool {
        CmuxConfigSnapshot.parse(json, validDensities: [], validMetrics: []).newTerminalOpensWorkspace
    }

    @Test func shortcutAndInWorkspaceRunsStayInCurrentWorkspace() {
        let on = Self.setting(.object(["newTerminal": .object(["opensWorkspace": .bool(true)])]))
        #expect(on)
        #expect(!NewTerminalWorkspaceSetting.opensWorkspace(setting: on, toggled: false, byPerson: true, byShortcut: true))
        #expect(!NewTerminalWorkspaceSetting.opensWorkspace(setting: on, toggled: true, byPerson: true, byShortcut: true))
        #expect(!NewTerminalWorkspaceSetting.opensWorkspace(setting: false, toggled: true, byPerson: true, byShortcut: true))
        #expect(!NewTerminalWorkspaceSetting.opensWorkspace(setting: on, toggled: false, byPerson: true, allowsWorkspace: false))
        #expect(!NewTerminalWorkspaceSetting.opensWorkspace(setting: false, toggled: true, byPerson: true, allowsWorkspace: false))
    }

    @Test func controlsFollowTheSettingAndOptionToggle() {
        let on = Self.setting(.object(["newTerminal": .object(["opensWorkspace": .bool(true)])]))
        #expect(NewTerminalWorkspaceSetting.opensWorkspace(setting: on, toggled: false, byPerson: true))
        #expect(!NewTerminalWorkspaceSetting.opensWorkspace(setting: on, toggled: true, byPerson: true))
        #expect(NewTerminalWorkspaceSetting.opensWorkspace(setting: false, toggled: true, byPerson: true))
        let off = Self.setting(.object([:]))
        #expect(!NewTerminalWorkspaceSetting.opensWorkspace(setting: off, toggled: false, byPerson: true))
    }

    @Test func nonUserRunsNeverOpenAWorkspace() {
        #expect(!NewTerminalWorkspaceSetting.opensWorkspace(setting: true, toggled: false, byPerson: false))
        #expect(!NewTerminalWorkspaceSetting.opensWorkspace(setting: false, toggled: true, byPerson: false))
    }
}
