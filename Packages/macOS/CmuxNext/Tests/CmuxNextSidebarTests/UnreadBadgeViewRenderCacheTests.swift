import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct UnreadBadgeViewRenderCacheTests {
    @Test func cachesLabelHeightLayoutAndResolvedThemeLayerState() {
        let badge = UnreadBadgeView(frame: NSRect(x: 0, y: 0, width: 32, height: 18))
        var heightMeasures = 0
        var layoutPasses = 0
        var layerUpdates = 0
        badge.measureLabelHeight = { label in
            heightMeasures += 1
            return label.intrinsicContentSize.height
        }
        badge.onLayoutPass = { layoutPasses += 1 }
        badge.onUpdateLayer = { layerUpdates += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(badge)

        badge.configure(.count(7))
        badge.layout()
        #expect(heightMeasures == 1)
        #expect(layoutPasses == 1)

        badge.layout()
        #expect(heightMeasures == 1)
        #expect(layoutPasses == 1)

        badge.updateLayer()
        let afterLight = layerUpdates
        #expect(afterLight >= 1)
        badge.updateLayer()
        #expect(layerUpdates == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        badge.updateLayer()
        #expect(layerUpdates > afterLight)

        badge.configure(.count(42))
        badge.layout()
        #expect(heightMeasures == 2)
        #expect(layoutPasses == 2)
    }
}
