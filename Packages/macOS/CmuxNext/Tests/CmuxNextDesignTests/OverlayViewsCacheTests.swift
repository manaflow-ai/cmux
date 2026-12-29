import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct OverlayViewsCacheTests {
    @Test func cachesOverlayClipMaskAndScrimAlphaAcrossThemeChanges() {
        let clip = OverlayClipView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        var clipApplies = 0
        clip.onApplyClip = { clipApplies += 1 }

        let rects = [NSRect(x: 0, y: 0, width: 200, height: 300)]
        clip.setVisibleRects(rects, whole: false)
        #expect(clipApplies == 1)
        clip.setVisibleRects(rects, whole: false)
        #expect(clipApplies == 1)

        // Changing rects or toggling whole invalidates clip cache.
        clip.setVisibleRects([NSRect(x: 0, y: 0, width: 250, height: 300)], whole: false)
        #expect(clipApplies == 2)
        clip.setVisibleRects([], whole: true)
        #expect(clipApplies == 3)
        clip.setVisibleRects([], whole: true)
        #expect(clipApplies == 3)

        // OverlayScrimView caches scrimAlpha and invalidates on light -> dark theme switch.
        let scrim = OverlayScrimView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        var scrimUpdates = 0
        scrim.onUpdateLayer = { scrimUpdates += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(scrim)

        scrim.updateLayer()
        let afterLight = scrimUpdates
        scrim.updateLayer()
        #expect(scrimUpdates == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        scrim.updateLayer()
        #expect(scrimUpdates == afterLight + 1)
        scrim.updateLayer()
        #expect(scrimUpdates == afterLight + 1)
    }
}
