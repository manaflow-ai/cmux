import CmuxNextSettings
import Testing

/// `updates.idleInstallMaxWaitSeconds` and `updates.idleInstallQuietSeconds`: a nightly installs a
/// downloaded update by itself after 60 quiet seconds, and never waits more than 10 minutes.
/// Only the person sets them, in cmux.json: the page folded them into Automatic Updates (cmux#51125).
struct UpdatesIdleInstallSettingTests {
    private static func parse(_ updates: [String: JSONValue]) -> CmuxConfigSnapshot {
        CmuxConfigSnapshot.parse(.object(["updates": .object(updates)]), validDensities: [], validMetrics: [])
    }

    @Test func tenMinutesAndSixtySecondsWhenUnset() {
        let snapshot = Self.parse([:])
        #expect(snapshot.updates.idleInstallMaxWaitSeconds == 600)
        #expect(snapshot.updates.idleInstallQuietSeconds == 60)
        #expect(snapshot.diagnostics.isEmpty)
    }

    @Test func valuesInRangeLoad() {
        let snapshot = Self.parse(["idleInstallMaxWaitSeconds": .number(300), "idleInstallQuietSeconds": .number(30)])
        #expect(snapshot.updates.idleInstallMaxWaitSeconds == 300)
        #expect(snapshot.updates.idleInstallQuietSeconds == 30)
    }

    /// Like every number setting, a value past the range clamps to its edge and says why.
    @Test func anOutOfRangeCapClampsToTheRangeAndSaysWhy() {
        let snapshot = Self.parse(["idleInstallMaxWaitSeconds": .number(86_400)])
        #expect(snapshot.updates.idleInstallMaxWaitSeconds == UpdatesSettings.idleInstallMaxWaitRange.upperBound)
        #expect(snapshot.diagnostics.contains { $0.path == "updates.idleInstallMaxWaitSeconds" })
    }

    @Test(arguments: ["updates.idleInstallMaxWaitSeconds", "updates.idleInstallQuietSeconds"])
    func agentsMayNotSetIt(key: String) {
        #expect(SettingsSchema.agentRefusedKeys[key] == .userOnly)
        #expect(!SettingsSchema.agentSettableKeys.contains(key))
    }

    @Test func bothRowsAreCmuxJSONOnlyAndNoCardShowsThem() throws {
        let keys = ["updates.idleInstallMaxWaitSeconds", "updates.idleInstallQuietSeconds"]
        for key in keys {
            let descriptor = try #require(SettingsSchema.descriptor(for: key.split(separator: ".").map(String.init)))
            #expect(descriptor.page != .shown, "\(key) shows on the page again")
        }
        let shown = SettingsPageLayout().categories().flatMap(\.groups).flatMap(\.rows)
        #expect(!shown.contains { keys.contains($0) })
    }
}
