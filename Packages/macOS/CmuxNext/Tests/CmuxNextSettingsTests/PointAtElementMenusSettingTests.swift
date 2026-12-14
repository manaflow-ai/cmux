import CmuxNextSettings
import Testing

/// `developerTools.pointAtElement` (Leo 2026-12-10: "flag the point at element in context menus as a dev feature
/// and have it normally off. you can toggle it in settings/command palette"): a switch on Settings > Developer,
/// off by default, that the Command Palette lists in every build.
struct PointAtElementMenusSettingTests {
    @Test func theRowIsAnOffSwitchThePaletteLists() throws {
        let descriptor = try #require(SettingsSchema.descriptor(for: ["developerTools", "pointAtElement"]))
        #expect(descriptor.kind == .toggle)
        #expect(descriptor.defaultValue == .bool(false))
        #expect(descriptor.isShownOnSettingsPage)
        #expect(descriptor.isPaletteListed(developerTools: false))
        #expect(descriptor.isPaletteListed(developerTools: true))
    }

    @Test func onlyALiteralTrueTurnsItOn() {
        let setting = PointAtElementMenusSetting()
        #expect(setting.value(in: .object([:])) == false)
        #expect(setting.value(in: .object(["developerTools": .object(["pointAtElement": .bool(true)])])) == true)
        #expect(setting.value(in: .object(["developerTools": .object(["pointAtElement": .bool(false)])])) == false)
    }
}
