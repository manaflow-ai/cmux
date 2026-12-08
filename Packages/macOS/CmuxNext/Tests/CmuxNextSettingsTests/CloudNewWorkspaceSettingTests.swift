import Testing
@testable import CmuxNextSettings

/// Cloud settings read from cmux.json.
struct CloudNewWorkspaceSettingTests {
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
}
