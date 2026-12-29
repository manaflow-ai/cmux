import AppKit
import CmuxNextDesign
@testable import CmuxNextUpdater
import Testing

@MainActor
struct ShareCmuxViewCacheTests {
    @Test func skipsRedundantThemeColorWritesUntilScopeChanges() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 320))
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(host)

        let view = ShareCmuxView(writeToPasteboard: { _ in })
        host.addSubview(view)
        view.viewDidChangeEffectiveAppearance()
        let afterLight = view.colorsApplyCount
        #expect(afterLight >= 1)

        view.viewDidChangeEffectiveAppearance()
        view.viewDidMoveToWindow()
        #expect(view.colorsApplyCount == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(view.colorsApplyCount == afterLight + 1)

        view.viewDidChangeEffectiveAppearance()
        #expect(view.colorsApplyCount == afterLight + 1)
    }
}
