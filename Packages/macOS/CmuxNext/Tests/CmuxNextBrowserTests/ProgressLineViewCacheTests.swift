import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Testing

@MainActor @Suite struct ProgressLineViewCacheTests {
    @Test func skipsIdenticalBarLayoutsAndCachesResolvedFocusRingColor() {
        let line = ProgressLineView(frame: NSRect(x: 0, y: 0, width: 200, height: 2))
        var barLayouts = 0
        var colorUpdates = 0
        line.onLayoutBar = { barLayouts += 1 }
        line.onUpdateColor = { colorUpdates += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(line)

        line.set(progress: 0.5, visible: true)
        #expect(barLayouts == 1)
        line.layout()
        #expect(barLayouts == 1)

        line.frame = NSRect(x: 0, y: 0, width: 320, height: 2)
        line.layout()
        #expect(barLayouts == 2)

        line.viewDidChangeEffectiveAppearance()
        let afterLight = colorUpdates
        line.viewDidChangeEffectiveAppearance()
        #expect(colorUpdates == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        line.viewDidChangeEffectiveAppearance()
        #expect(colorUpdates > afterLight)
    }
}
