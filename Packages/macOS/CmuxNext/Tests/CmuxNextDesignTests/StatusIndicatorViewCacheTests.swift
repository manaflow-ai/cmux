import AppKit
@testable import CmuxNextDesign
import CmuxNextDesignTokens
import Testing

@MainActor @Suite struct StatusIndicatorViewCacheTests {
    @Test func cachesLayerColorsAndInvalidatesOnThemeStatusAndSpinnerChanges() {
        _ = NSApplication.shared
        let view = StatusIndicatorView(frame: NSRect(x: 0, y: 0, width: 16, height: 16))
        var colorApplies = 0
        view.onApplyLayerColors = { colorApplies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        view.updateLayer()
        #expect(colorApplies == 1)
        view.updateLayer()
        #expect(colorApplies == 1)

        // Toggling usesStatusColors invalidates cache.
        view.usesStatusColors = true
        view.updateLayer()
        #expect(colorApplies == 2)
        view.updateLayer()
        #expect(colorApplies == 2)

        // Changing spinnerColor invalidates cache.
        view.spinnerColor = NSColor(srgbRed: 0.2, green: 0.5, blue: 0.9, alpha: 1)
        view.updateLayer()
        #expect(colorApplies == 3)
        view.updateLayer()
        #expect(colorApplies == 3)

        // Switching theme scope light -> dark invalidates cache.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.updateLayer()
        #expect(colorApplies == 4)
        view.updateLayer()
        #expect(colorApplies == 4)
    }
}
