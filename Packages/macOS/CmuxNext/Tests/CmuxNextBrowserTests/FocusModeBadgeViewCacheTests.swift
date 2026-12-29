import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Testing

@MainActor @Suite struct FocusModeBadgeViewCacheTests {
    @Test func skipsIdenticalArmedWritesAndCachesResolvedThemeColors() {
        let badge = FocusModeBadgeView(frame: .zero)
        var showWrites = 0
        var layerUpdates = 0
        badge.onShowWrite = { showWrites += 1 }
        badge.onUpdateLayer = { layerUpdates += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(badge)

        badge.show(armed: false)
        #expect(showWrites == 0)

        badge.show(armed: true)
        #expect(showWrites == 1)
        badge.show(armed: true)
        #expect(showWrites == 1)

        badge.updateLayer()
        let afterLight = layerUpdates
        badge.updateLayer()
        #expect(layerUpdates == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        badge.updateLayer()
        #expect(layerUpdates > afterLight)
    }
}
