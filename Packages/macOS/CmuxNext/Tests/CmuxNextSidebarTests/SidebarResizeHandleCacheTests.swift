import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct SidebarResizeHandleCacheTests {
    @Test func cachesLineFrameLayoutAndResolvedThemeColors() {
        let handle = SidebarResizeHandle(frame: NSRect(x: 0, y: 0, width: 10, height: 400))
        handle.edgeOffset = 5
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(handle)

        var frameUpdates = 0
        var themeApplies = 0
        handle.onUpdateLineFrame = { frameUpdates += 1 }
        handle.onApplyTheme = { themeApplies += 1 }

        handle.layout()
        handle.layout()
        #expect(frameUpdates == 1)

        // Changing lineMinY updates line frame once.
        handle.lineMinY = 24
        handle.layout()
        #expect(frameUpdates == 2)

        // Theme application caches resolved divider color across repeat callbacks.
        handle.viewDidChangeEffectiveAppearance()
        #expect(themeApplies == 1)
        handle.viewDidChangeEffectiveAppearance()
        #expect(themeApplies == 1)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        handle.viewDidChangeEffectiveAppearance()
        #expect(themeApplies == 2)
        handle.viewDidChangeEffectiveAppearance()
        #expect(themeApplies == 2)
    }
}
