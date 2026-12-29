import AppKit
@testable import CmuxNextDesign
import Foundation
import Testing

@MainActor @Suite struct CmuxToastDividerCacheTests {
    @Test func cachesResolvedDividerColorAndInvalidatesOnThemeChange() {
        let reduceTransparency = ReduceTransparency(system: { true }, changes: NotificationCenter())
        let divider = CmuxToastDivider(reduceTransparency: reduceTransparency)
        var updates = 0
        divider.onUpdateLayer = { updates += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(divider)

        divider.updateLayer()
        let afterLight = updates
        #expect(afterLight >= 1)
        divider.updateLayer()
        #expect(updates == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        divider.updateLayer()
        #expect(updates > afterLight)
    }
}
