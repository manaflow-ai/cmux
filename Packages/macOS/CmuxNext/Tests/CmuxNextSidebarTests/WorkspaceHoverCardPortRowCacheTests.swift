import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct WorkspaceHoverCardPortRowCacheTests {
    @Test func cachesFillLayoutAndResolvedHoverPaint() {
        let view = WorkspaceHoverCardPortRow()
        view.frame = NSRect(x: 0, y: 0, width: 220, height: 24)
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var layoutPasses = 0
        var paintCalls = 0
        view.onLayoutPass = { layoutPasses += 1 }
        view.onPaint = { paintCalls += 1 }

        view.layout()
        view.layout()
        #expect(layoutPasses == 1)

        view.frame = NSRect(x: 0, y: 0, width: 250, height: 24)
        view.layout()
        #expect(layoutPasses == 2)

        // Setting isHovered to false when already false does not trigger paint.
        view.isHovered = false
        #expect(paintCalls == 0)

        view.isHovered = true
        #expect(paintCalls == 1)
        view.isHovered = true
        view.applyColors()
        #expect(paintCalls == 1)

        // Theme switch while hovered invalidates PaintKey once.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(paintCalls == 2)
        view.viewDidChangeEffectiveAppearance()
        #expect(paintCalls == 2)

        // Unhovering updates paint once.
        view.isHovered = false
        #expect(paintCalls == 3)
        view.viewDidChangeEffectiveAppearance()
        #expect(paintCalls == 3)
    }
}
