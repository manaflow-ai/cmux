import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import Testing

@Suite("TabGroupBandCell cache")
@MainActor
struct TabGroupBandCellCacheTests {
    @Test func skipsIdenticalGeometryAndColorAppliesAndRefreshesOnThemeSwitch() {
        let light = ThemeInput(
            background: ThemeRGB(hex: 0xF7F7F7),
            foreground: ThemeRGB(hex: 0x111111)
        )
        let dark = ThemeInput(
            background: ThemeRGB(hex: 0x151518),
            foreground: ThemeRGB(hex: 0xF2F2F4)
        )
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)

        let cell = TabGroupBandCell(color: .none)
        var geos = 0
        var colors = 0
        cell.onApplyGeometry = { geos += 1 }
        cell.onApplyColors = { colors += 1 }

        let span = CGRect(x: 10, y: 0, width: 180, height: 28)
        cell.apply(span: span, lineWidth: 180, lineHeight: 2, cornerRadius: 8, opacity: 1)
        cell.apply(span: span, lineWidth: 180, lineHeight: 2, cornerRadius: 8, opacity: 1)
        #expect(geos == 1)

        cell.apply(span: CGRect(x: 10, y: 0, width: 220, height: 28), lineWidth: 220, lineHeight: 2, cornerRadius: 8, opacity: 1)
        #expect(geos == 2)

        cell.themeScope = scope
        let afterLight = colors
        cell.updateColors()
        #expect(colors == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        cell.updateColors()
        #expect(colors == afterLight + 1)

        cell.updateColors()
        #expect(colors == afterLight + 1)
    }
}
