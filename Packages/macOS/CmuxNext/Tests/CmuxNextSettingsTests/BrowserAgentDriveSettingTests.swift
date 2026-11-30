import CmuxNextSettings
import Testing

/// `browser.agents.driveIndicator` (RFD 0125 D7.5): the marks a browser pane shows while an agent drives it.
/// Off by default (UI hold); its three other values are the gallery variants; an agent may not set it.
struct BrowserAgentDriveSettingTests {
    @Test func offByDefault() {
        let snapshot = CmuxConfigSnapshot.parse(.object([:]), validDensities: [], validMetrics: [])
        #expect(BrowserAgentDriveSetting.value(in: snapshot) == .off)
        #expect(SettingsSchema.descriptor(for: BrowserAgentDriveSetting.configPath)?.defaultValue == .string("off"))
    }

    @Test func eachVariantParses() {
        for style in BrowserAgentDriveIndicator.allCases {
            let root = JSONValue.object(["browser": .object(["agents": .object(["driveIndicator": .string(style.rawValue)])])])
            let snapshot = CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
            #expect(BrowserAgentDriveSetting.value(in: snapshot) == style)
            #expect(!snapshot.diagnostics.contains { $0.path == "browser.agents.driveIndicator" })
        }
        #expect(BrowserAgentDriveIndicator.allCases.map(\.rawValue) == ["off", "ringBorderStop", "borderStop", "ringStop"])
    }

    @Test func aBadValueIsOffWithADiagnostic() {
        let root = JSONValue.object(["browser": .object(["agents": .object(["driveIndicator": .string("loud")])])])
        let snapshot = CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
        #expect(BrowserAgentDriveSetting.value(in: snapshot) == .off)
        #expect(BrowserAgentDriveSetting.parse(root).1?.path == "browser.agents.driveIndicator")
    }

    /// The marks are how the person sees and ends an agent's control: an agent must not hide them.
    @Test func agentsMayNotSetIt() {
        #expect(!SettingsSchema.agentSettableKeys.contains("browser.agents.driveIndicator"))
    }
}
