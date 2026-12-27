import CmuxNextSettings
import Testing

/// The settings only the person at this Mac changes: consent, sharing, pairing, the update channel and
/// what agents may do without asking. A terminal's `--confirm` for one needs their own click or key.
struct SecuritySettingsTests {
    @Test(arguments: ["mobile.autoApprovePhones", "macScreen.shareWithoutAsking", "remote.endSharingOnQuit",
                      "updates.channel", "agents.defaultPermissionMode", "sessions.allowFullAccess", "computerUse.mode",
                      "labs.voiceRoom", "labs.voiceRoomURL", "agents.envExclude", "cloud.useMyGitHubLogin", "cloud.githubAuthMode"])
    func aSecuritySettingNeedsThePersonHere(key: String) {
        #expect(SettingsSchema.needsPersonHere(key.split(separator: ".").map(String.init)))
        #expect(!SettingsSchema.agentSettableKeys.contains(key))
    }

    /// A write to the object above one replaces it too.
    @Test func theObjectAboveOneNeedsThePersonHere() {
        #expect(SettingsSchema.needsPersonHere(["mobile"]))
        #expect(SettingsSchema.needsPersonHere(["agents", "trust"]))
    }

    /// Another spelling of one is that setting.
    @Test(arguments: [["agents.trust.autoTrust"], ["agents.trust", "autoTrust"], ["Agents", "trust"],
                      ["agents[\"trust\"]", "", "autotrust"], ["mobile."]])
    func anotherSpellingNeedsThePersonHere(path: [String]) {
        #expect(SettingsSchema.needsPersonHere(path))
    }

    /// The names classic gave one: the app moves them to the setting at its next launch (cmux-config
    /// `migrations::classic`), so a write of the old name is a write of the setting.
    @Test(arguments: [["automation", "claudeBinaryPath"], ["integrations", "claudeCode", "customClaudePath"], ["integrations"],
                      ["browser", "interceptTerminalOpenCommandInCmuxBrowser"]])
    func aClassicNameOfOneNeedsThePersonHere(path: [String]) {
        #expect(SettingsSchema.needsPersonHere(path))
        #expect(SettingsSchema.protectedSetting(replacing: path) != nil)
    }

    @Test(arguments: [["appearance", "density"], ["palette", "pins"], ["history", "terminalCommands"], ["appearance"]])
    func anotherSettingDoesNot(path: [String]) {
        #expect(!SettingsSchema.needsPersonHere(path))
    }
}
