import AppKit
import CmuxNextDesign
@testable import CmuxNextServer
import Testing

@MainActor @Suite struct AddDeviceComponentsCacheTests {
    @Test func cachesResolvedThemeStateAcrossHairlineAndCommandWell() {
        let hairline = AddDeviceHairline(frame: .zero)
        let well = AddDeviceCommandWell(command: "cmux connect", width: 280, accessibilityID: "addDevice.cmd")

        var hairlineApplies = 0
        var wellApplies = 0
        hairline.onApplyTheme = { hairlineApplies += 1 }
        well.onApplyTheme = { wellApplies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(hairline)
        scope.root(well)

        hairline.viewDidChangeEffectiveAppearance()
        well.viewDidChangeEffectiveAppearance()
        let afterLightHairline = hairlineApplies
        let afterLightWell = wellApplies

        hairline.viewDidChangeEffectiveAppearance()
        well.viewDidChangeEffectiveAppearance()
        #expect(hairlineApplies == afterLightHairline)
        #expect(wellApplies == afterLightWell)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        hairline.viewDidChangeEffectiveAppearance()
        well.viewDidChangeEffectiveAppearance()
        #expect(hairlineApplies > afterLightHairline)
        #expect(wellApplies > afterLightWell)
    }
}
