import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
struct HoverCardAccessoryViewCacheTests {
    @Test func skipsRedundantPathLayoutAndThemeColorsUntilInputsOrScopeChange() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 80, height: 24))
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(host)

        let view = HoverCardAccessoryView(frame: NSRect(x: 0, y: 0, width: 64, height: 16))
        host.addSubview(view)
        view.accessory = .ring(0.5, tone: .secondary)
        #expect(view.colorsApplyCount == 1)

        view.layout()
        #expect(view.layoutApplyCount == 1)

        view.layout()
        #expect(view.layoutApplyCount == 1)

        view.applyColors()
        #expect(view.colorsApplyCount == 1)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.applyColors()
        #expect(view.colorsApplyCount == 2)

        view.applyColors()
        #expect(view.colorsApplyCount == 2)

        view.accessory = .ring(0.75, tone: .secondary)
        view.layout()
        #expect(view.layoutApplyCount == 2)
    }
}
