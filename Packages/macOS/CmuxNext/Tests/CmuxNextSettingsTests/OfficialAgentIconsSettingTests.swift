import CmuxNextSettings
import Testing

/// `appearance.officialAgentIcons` (Austin 2026-12-15: the Mac keeps the Claude spark and the OpenAI logo; the
/// Codex and Claude Code app marks are an opt-in): a switch in Settings > Appearance, off by default, that the
/// Command Palette, `cmux settings` and MCP reach through its one descriptor.
struct OfficialAgentIconsSettingTests {
    @Test func theRowIsAnOffSwitchOnEverySurface() throws {
        let descriptor = try #require(SettingsSchema.descriptor(for: ["appearance", "officialAgentIcons"]))
        #expect(descriptor.kind == .toggle)
        #expect(descriptor.defaultValue == .bool(false))
        #expect(descriptor.isShownOnSettingsPage)
        #expect(descriptor.isPaletteListed(developerTools: false))
        #expect(OfficialAgentIconsSetting.configPath == ["appearance", "officialAgentIcons"])
    }

    @Test func onlyALiteralTrueTurnsItOn() {
        let setting = OfficialAgentIconsSetting()
        #expect(setting.value(in: .object([:])) == false)
        #expect(setting.value(in: .object(["appearance": .object(["officialAgentIcons": .bool(true)])])) == true)
        #expect(setting.value(in: .object(["appearance": .object(["officialAgentIcons": .bool(false)])])) == false)
        #expect(setting.value(in: .object(["appearance": .object(["officialAgentIcons": .string("true")])])) == false)
    }
}
