import CmuxNextSettings
import Testing

struct HelperSourcesSettingTests {
    @Test func theChoiceIsVisibleAndOnlyThePersonCanChangeIt() throws {
        let row = try #require(SettingsSchema.descriptor(for: ["helpers", "allowedSources"]))
        #expect(row.defaultValue == .string("any"))
        #expect(row.isPaletteListed(developerTools: false))
        #expect(row.isShownOnSettingsPage)
        #expect(SettingsSchema.agentRefusedKeys[row.id] == .userOnly)
        #expect(!SettingsSchema.agentSettableKeys.contains(row.id))
        let privacy = try #require(SettingsPageLayout().categories().first { $0.spec.id == "privacy" })
        #expect(privacy.groups.contains { $0.rows.contains(row.id) })
    }

    @Test func onlyTheTwoSourceChoicesAreValid() {
        #expect(HelpersAllowedSourcesSetting.read([:]) == .any)
        for raw in ["any", "developerID", "unknown"] {
            let root: JSONValue = ["helpers": ["allowedSources": .string(raw)]]
            let snapshot = CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
            let expected: RemoteLayerHelperAllowedSources = raw == "developerID" ? .developerID : .any
            #expect(HelpersAllowedSourcesSetting.read(snapshot.root) == expected)
            let refused = snapshot.diagnostics.contains { $0.path == "helpers.allowedSources" }
            #expect(refused == (raw == "unknown"))
        }
    }

    @Test func forcedPolicyOverridesAndLocksTheRowInEitherDirection() {
        for raw in ["any", "developerID"] {
            let other = raw == "any" ? "developerID" : "any"
            let file: JSONValue = ["helpers": ["allowedSources": .string(other)]]
            let managed = ManagedPreferences(forced: ["HelpersAllowedSources": .string(raw)])
            let effective = EffectiveSettings.merge(file: file, managed: managed, team: .none)
            #expect(HelpersAllowedSourcesSetting.read(effective.root).rawValue == raw)
            #expect(effective.managedKeys["helpers.allowedSources"] == .device)
            #expect(effective.fileRoot == file)
        }
    }

    @Test func recommendedOrInvalidPolicyCannotWeakenTheUserSetting() {
        let file: JSONValue = ["helpers": ["allowedSources": "developerID"]]
        for managed in [ManagedPreferences(recommended: ["HelpersAllowedSources": "any"]),
                        ManagedPreferences(forced: ["HelpersAllowedSources": "unknown"])] {
            let effective = EffectiveSettings.merge(file: file, managed: managed, team: .none)
            #expect(HelpersAllowedSourcesSetting.read(effective.root) == .developerID)
            #expect(effective.managedKeys["helpers.allowedSources"] == nil)
        }
    }
}
