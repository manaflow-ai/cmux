import Testing
@testable import CmuxNextSettings

/// `cloud.newWorkspacesInCloud` and `cloud.newWorkspaceFolder` (#26062): read from cmux.json, and
/// offered in Settings > Machines and the palette's Toggle Setting.
struct CloudNewWorkspaceSettingTests {
    @Test func defaultsAreLocalAndInherit() {
        let setting = CloudNewWorkspaceSetting()
        #expect(setting.inCloud(in: .object([:])) == false)
        #expect(setting.folder(in: .object([:])) == .inherit)
    }

    @Test func readsTheWrittenValuesAndIgnoresBadOnes() {
        let setting = CloudNewWorkspaceSetting()
        let on = JSONValue.object(["cloud": .object(["newWorkspacesInCloud": .bool(true), "newWorkspaceFolder": .string("empty")])])
        #expect(setting.inCloud(in: on))
        #expect(setting.folder(in: on) == .empty)
        let bad = JSONValue.object(["cloud": .object(["newWorkspacesInCloud": .string("yes"), "newWorkspaceFolder": .string("home")])])
        #expect(setting.inCloud(in: bad) == false)
        #expect(setting.folder(in: bad) == .inherit)
    }

    @Test func personalGitHubLoginIsOffUnlessOptedIn() throws {
        let setting = CloudNewWorkspaceSetting()
        let on = JSONValue.object(["cloud": .object(["useMyGitHubLogin": .bool(true)])])
        let off = JSONValue.object(["cloud": .object(["useMyGitHubLogin": .bool(false)])])
        // Opt-in: unset defaults to off, so personal GitHub logins are never carried silently.
        #expect(!setting.useMyGitHubLogin(personal: .object([:]), effective: .object([:])))
        #expect(setting.useMyGitHubLogin(personal: on, effective: on))
        // The person's own off, an administrator's off, or a policy trying to force on all stay off.
        #expect(!setting.useMyGitHubLogin(personal: off, effective: off))
        #expect(!setting.useMyGitHubLogin(personal: .object([:]), effective: off))
        #expect(!setting.useMyGitHubLogin(personal: on, effective: off))
        #expect(!setting.useMyGitHubLogin(personal: .object([:]), effective: on))
        // A value that is not a boolean is no answer: the default (off) stands.
        for value in [JSONValue.string("true"), JSONValue.string("false"), .null] {
            let root = JSONValue.object(["cloud": .object(["useMyGitHubLogin": value])])
            #expect(!setting.useMyGitHubLogin(personal: root, effective: root))
        }
        let row = try #require(SettingsSchema.all.first { $0.id == "cloud.useMyGitHubLogin" })
        #expect(row.defaultValue == .bool(false))
        #expect(row.isShownOnSettingsPage)
        #expect(SettingsSchema.agentRefusedKeys[row.id] == .userOnly)
    }

    @Test func personalGitHubLoginPolicyCanDisableSharingButCannotForceIt() {
        let key = "cloud.useMyGitHubLogin"
        let setting = CloudNewWorkspaceSetting()
        let path = CloudNewWorkspaceSetting.useMyGitHubLoginPath
        let granted = JSONValue.object([:]).setting(.bool(true), at: path)
        let declined = JSONValue.object([:]).setting(.bool(false), at: path)
        let policyOn = [key: JSONValue.bool(true)]
        let policyOff = [key: JSONValue.bool(false)]
        let managersOn = ManagedPreferences(forced: policyOn, recommended: policyOn)
        let teamOn = TeamPolicyLayer(defaults: policyOn, enforced: policyOn)
        // A policy's on never overrides the person's file: unset and off stay off; only explicit opt-in is on.
        for file in [JSONValue.object([:]), declined, granted] {
            let result = EffectiveSettings.merge(file: file, managed: managersOn, team: teamOn)
            #expect(result.root.value(at: path) == file.value(at: path))
            #expect(result.managedKeys[key] == nil)
            #expect(setting.useMyGitHubLogin(personal: result.fileRoot, effective: result.root) == (file == granted))
        }
        let teamOff = TeamPolicyLayer(teamName: "Team", enforced: policyOff)
        let disabled = EffectiveSettings.merge(file: granted, managed: managersOn, team: teamOff)
        #expect(disabled.managedKeys[key] == .team("Team"))
        #expect(!setting.useMyGitHubLogin(personal: disabled.fileRoot, effective: disabled.root))
        let deviceOff = EffectiveSettings.merge(file: JSONValue.object([:]), managed: ManagedPreferences(forced: policyOff), team: teamOn)
        #expect(deviceOff.managedKeys[key] == .device)
        #expect(!setting.useMyGitHubLogin(personal: deviceOff.fileRoot, effective: deviceOff.root))
        // RFD 0241: a policy's off is told apart from the person's own (`policy_off` versus `off`).
        #expect(setting.useMyGitHubLoginPolicyOff(personal: disabled.fileRoot, effective: disabled.root))
        #expect(setting.useMyGitHubLoginPolicyOff(personal: deviceOff.fileRoot, effective: deviceOff.root))
        let ownOff = EffectiveSettings.merge(file: declined, managed: ManagedPreferences(forced: policyOff), team: teamOff)
        #expect(!setting.useMyGitHubLoginPolicyOff(personal: ownOff.fileRoot, effective: ownOff.root))
        let plainOn = EffectiveSettings.merge(file: granted, managed: managersOn, team: teamOn)
        #expect(!setting.useMyGitHubLoginPolicyOff(personal: plainOn.fileRoot, effective: plainOn.root))
        let plainUnset = EffectiveSettings.merge(file: JSONValue.object([:]), managed: managersOn, team: teamOn)
        #expect(!setting.useMyGitHubLoginPolicyOff(personal: plainUnset.fileRoot, effective: plainUnset.root))
    }

    @Test func githubAuthModeDefaultsToUnsetAndReadsValidChoices() throws {
        let setting = CloudNewWorkspaceSetting()
        #expect(setting.githubAuthMode(in: .object([:])) == .unset)
        for (raw, expected): (String, CloudGitHubAuthMode) in [
            ("unset", .unset), ("app", .app), ("local", .local), ("none", .none),
        ] {
            let root = JSONValue.object(["cloud": .object(["githubAuthMode": .string(raw)])])
            #expect(setting.githubAuthMode(in: root) == expected)
        }
        let bad = JSONValue.object(["cloud": .object(["githubAuthMode": .string("invalid")])])
        #expect(setting.githubAuthMode(in: bad) == .unset)
        let row = try #require(SettingsSchema.all.first { $0.id == "cloud.githubAuthMode" })
        #expect(row.section == .machines)
        #expect(row.defaultValue == .string("unset"))
        #expect(row.isShownOnSettingsPage)
        #expect(SettingsSchema.agentRefusedKeys[row.id] == .userOnly)
    }

    /// `cloud.defaultImage` (Settings > Cloud > Default Image): Auto unless an environment id is set,
    /// and the chat page follows it, so a new Cloud chat starts from it.
    @Test func defaultImageIsAutoUnlessSetAndTheChatFollowsIt() throws {
        let setting = CloudNewWorkspaceSetting()
        #expect(setting.defaultImage(in: .object([:])) == "auto")
        #expect(setting.defaultImage(in: .object(["cloud": .object(["defaultImage": .string("")])])) == "auto")
        #expect(setting.defaultImage(in: .object(["cloud": .object(["defaultImage": .bool(true)])])) == "auto")
        let picked = JSONValue.object(["cloud": .object(["defaultImage": .string("env_000000000000000000000123")])])
        #expect(setting.defaultImage(in: picked) == "env_000000000000000000000123")
        let row = try #require(SettingsSchema.all.first { $0.id == "cloud.defaultImage" })
        #expect(row.section == .machines)
        #expect(row.defaultValue == .string("auto"))
        #expect(row.isShownOnSettingsPage)
        // The environment every new Cloud chat boots in, with its setup and egress: the person picks it.
        #expect(SettingsSchema.agentRefusedKeys["cloud.defaultImage"] == .userOnly)
        #expect(!SettingsSchema.agentSettableKeys.contains("cloud.defaultImage"))
        #expect(AgentPaneDisplaySetting.followedAppPaths.contains(CloudNewWorkspaceSetting.defaultImagePath))
        #expect(AgentPaneDisplaySetting(fileRoot: picked).values["cloud.defaultImage"] == .string("env_000000000000000000000123"))
    }

    @Test func theToggleIsOnTheSettingsPageAndInThePalette() throws {
        let toggle = try #require(SettingsSchema.all.first { $0.id == "cloud.newWorkspacesInCloud" })
        #expect(toggle.section == .machines)
        #expect(toggle.isShownOnSettingsPage)
        #expect(toggle.isPaletteExposed)
        let folder = try #require(SettingsSchema.all.first { $0.id == "cloud.newWorkspaceFolder" })
        #expect(folder.defaultValue == .string("inherit"))
        // An agent can't turn on copying the person's folders to a paid machine.
        #expect(SettingsSchema.agentRefusedKeys["cloud.newWorkspacesInCloud"] != nil)
        #expect(SettingsSchema.agentRefusedKeys["cloud.newWorkspaceFolder"] != nil)
    }

    /// Leo, 2026-11-27: "remember we need to be able to toggle a chat on and off of autocloud"; 2026-11-29: "local to
    /// autocloud/forced cloud"; 2026-12-01: "this is not an experiment. dont do off by default".
    @Test func everyChatIsOfferedLocalCloudAndAutoWithNoSetting() {
        let offered = CmuxConfigSnapshot.offeredPlaceModes
        #expect(offered == ["local", "cloud", "auto"])
    }

    /// AutoCloud is gated behind `labs.autoCloud` until launch: off (the default), Auto is not offered and
    /// `cloud.autoCloud` reads as off; on, both are as the person set them.
    @Test func autoCloudWaitsForItsLabsFlag() {
        let setting = CloudNewWorkspaceSetting()
        func snapshot(_ root: JSONValue) -> CmuxConfigSnapshot {
            CmuxConfigSnapshot(root: root, density: nil, metrics: [:], shortcuts: [:], diagnostics: [])
        }
        let keyOnly = JSONValue.object(["cloud": .object(["autoCloud": .bool(true)])])
        #expect(!setting.autoCloud(in: keyOnly))
        #expect(snapshot(.object([:])).placeModes == ["local", "cloud"])
        #expect(snapshot(keyOnly).placeModes == ["local", "cloud"])
        let labOn = JSONValue.object(["labs": .object(["autoCloud": .bool(true)])])
        #expect(!setting.autoCloud(in: labOn))
        #expect(snapshot(labOn).placeModes == ["local", "cloud", "auto"])
        let both = JSONValue.object(["labs": .object(["autoCloud": .bool(true)]), "cloud": .object(["autoCloud": .bool(true)])])
        #expect(setting.autoCloud(in: both))
        // The chat page never sees AutoCloud on while the flag is off.
        #expect(AgentPaneDisplaySetting(fileRoot: keyOnly).values["cloud.autoCloud"] == nil)
        #expect(AgentPaneDisplaySetting(fileRoot: both).values["cloud.autoCloud"] == .bool(true))
    }
}
