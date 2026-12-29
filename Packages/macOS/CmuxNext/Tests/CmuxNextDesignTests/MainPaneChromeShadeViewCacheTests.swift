import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
struct MainPaneChromeShadeViewCacheTests {
    @Test func skipsRedundantShadeAndDividerRebuildsUntilGeometryOrThemeChanges() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(host)

        let view = MainPaneChromeShadeView(frame: host.bounds)
        host.addSubview(view)
        let card = CGRect(x: 20, y: 20, width: 760, height: 540)
        let dividers = [CGRect(x: 20, y: 560, width: 760, height: 0)]
        view.update(card: card, radius: 10, alpha: 0.25, dividers: dividers)

        let afterLightShade = view.shadeRebuildCount
        let afterLightDivider = view.dividerRebuildCount
        #expect(afterLightShade >= 1)
        #expect(afterLightDivider >= 1)

        view.viewDidChangeEffectiveAppearance()
        view.setFrameSize(view.frame.size)
        #expect(view.shadeRebuildCount == afterLightShade)
        #expect(view.dividerRebuildCount == afterLightDivider)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        let afterDarkShade = view.shadeRebuildCount
        let afterDarkDivider = view.dividerRebuildCount
        if Metrics.tabRowDividerStrength > 0 {
            #expect(afterDarkDivider == afterLightDivider + 1)
        }

        view.viewDidChangeEffectiveAppearance()
        #expect(view.shadeRebuildCount == afterDarkShade)
        #expect(view.dividerRebuildCount == afterDarkDivider)

        view.setFrameSize(NSSize(width: 900, height: 650))
        #expect(view.shadeRebuildCount == afterDarkShade + 1)
    }
}
