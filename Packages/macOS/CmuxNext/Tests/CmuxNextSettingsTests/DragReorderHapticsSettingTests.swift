import CmuxNextActions
import CmuxNextDesign
import CmuxNextSettings
import Testing

/// `ui.haptics.dragReorder`: Settings > Appearance > Density & Motion turns trackpad ticks during
/// drag-to-reorder on and off. On by default.
@MainActor
struct DragReorderHapticsSettingTests {
    @Test func theRowIsInAppearanceAndOnByDefault() throws {
        let descriptor = try #require(SettingsSchema.descriptor(for: ["ui", "haptics", "dragReorder"]))
        #expect(descriptor.section == .appearance)
        #expect(descriptor.kind == .toggle)
        #expect(descriptor.defaultValue == .bool(true))
        #expect(descriptor.isShownOnSettingsPage)
        #expect(SettingsSchema.agentSettable(descriptor) == true)
    }

    @Test func parserDefaultsOnAndHonorsFalse() {
        let setting = DragReorderHapticsSetting()
        #expect(setting.value(in: .object([:])) == true)
        #expect(setting.value(in: .object(["ui": .object(["haptics": .object(["dragReorder": .bool(true)])])])) == true)
        #expect(setting.value(in: .object(["ui": .object(["haptics": .object(["dragReorder": .bool(false)])])])) == false)
    }

    @Test func applierUpdatesDesignSettings() {
        let design = DesignSettings()
        let applier = SettingsApplier(design: design, registry: ActionRegistry())
        #expect(design.dragReorderHaptics == true)

        let offRoot: JSONValue = .object(["ui": .object(["haptics": .object(["dragReorder": .bool(false)])])])
        let off = CmuxConfigSnapshot.parse(offRoot, validDensities: [], validMetrics: [])
        applier.apply(off)
        #expect(design.dragReorderHaptics == false)

        let reset = CmuxConfigSnapshot.parse(.object([:]), validDensities: [], validMetrics: [])
        applier.apply(reset)
        #expect(design.dragReorderHaptics == true)
    }
}
