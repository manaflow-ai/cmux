import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Testing

@MainActor @Suite struct MachineBadgeViewCacheTests {
    @Test func skipsIdenticalShowWritesAndCachesResolvedThemeColors() {
        let badge = MachineBadgeView(frame: .zero)
        var showWrites = 0
        var layerUpdates = 0
        badge.onShowWrite = { showWrites += 1 }
        badge.onUpdateLayer = { layerUpdates += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(badge)

        badge.show(text: "cmux35", help: "Localhost on cmux35")
        #expect(showWrites == 1)
        let afterLight = layerUpdates

        badge.show(text: "cmux35", help: "Localhost on cmux35")
        #expect(showWrites == 1)
        #expect(layerUpdates == afterLight)

        badge.updateLayer()
        #expect(layerUpdates == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        badge.updateLayer()
        #expect(layerUpdates > afterLight)

        badge.show(text: "mac-studio", help: "Localhost on mac-studio")
        #expect(showWrites == 2)
    }
}
