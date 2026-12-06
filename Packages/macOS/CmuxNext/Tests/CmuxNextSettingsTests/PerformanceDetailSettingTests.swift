@testable import CmuxNextSettings
import Testing

/// `diagnostics.performanceDetail` (cmux doctor part 2): an off toggle in Settings > Privacy and Security that only
/// the person turns on, read as on only for a literal `true`.
@Suite struct PerformanceDetailSettingTests {
    @Test func itIsAnOffToggleInPrivacyThatAgentsMayNotChange() throws {
        let row = try #require(SettingsSchema.all.first { $0.path == PerformanceDetailSetting.configPath })
        #expect(PerformanceDetailSetting.configPath == ["diagnostics", "performanceDetail"])
        #expect(row.section == .home)
        #expect(row.kind == .toggle)
        #expect(SettingsSchema.agentRefusedKeys["diagnostics.performanceDetail"] == .privacy)
        #expect(!PerformanceDetailSetting().value(in: .object([:])))
        #expect(!PerformanceDetailSetting().value(in: .object(["diagnostics": .object(["performanceDetail": .string("true")])])))
        #expect(PerformanceDetailSetting().value(in: .object(["diagnostics": .object(["performanceDetail": .bool(true)])])))
    }
}
