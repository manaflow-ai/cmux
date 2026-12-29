import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct SidebarNowPlayingLevelsCacheTests {
    @Test func cachesBarUpdatesAndResolvedThemeColors() {
        let levels = SidebarNowPlayingLevels(frame: NSRect(x: 0, y: 0, width: SidebarNowPlayingLevels.width, height: 14))
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(levels)

        var barUpdates = 0
        var colorApplies = 0
        levels.onUpdateBars = { barUpdates += 1 }
        levels.onApplyColors = { colorApplies += 1 }

        levels.layout()
        levels.layout()
        #expect(barUpdates == 1)

        // Changing bounds invalidates UpdateKey once.
        levels.frame = NSRect(x: 0, y: 0, width: SidebarNowPlayingLevels.width, height: 18)
        levels.layout()
        levels.layout()
        #expect(barUpdates == 2)

        // Theme colors cache across repeated applyColors / appearance callbacks.
        levels.applyColors()
        levels.applyColors()
        levels.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == 1)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        levels.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == 2)
        levels.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == 2)
    }
}
