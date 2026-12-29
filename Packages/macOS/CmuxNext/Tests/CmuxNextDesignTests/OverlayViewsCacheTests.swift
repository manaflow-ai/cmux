import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite
struct OverlayViewsCacheTests {
    private static let light = ThemeInput(
        background: ThemeRGB(hex: 0xF5F5F7),
        foreground: ThemeRGB(hex: 0x1D1D1F)
    )
    private static let dark = ThemeInput(
        background: ThemeRGB(hex: 0x1E1E1E),
        foreground: ThemeRGB(hex: 0xE5E5E7)
    )

    @Test func clipViewSkipsIdenticalMasksAndScrimSkipsIdenticalAlphas() {
        let clip = OverlayClipView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let rects = [NSRect(x: 0, y: 0, width: 120, height: 200), NSRect(x: 180, y: 0, width: 120, height: 200)]

        clip.setVisibleRects(rects, whole: false)
        #expect(clip.clipMaskUpdateCount == 1)

        clip.setVisibleRects(rects, whole: false)
        clip.setVisibleRects(rects, whole: false)
        #expect(clip.clipMaskUpdateCount == 1)

        clip.setVisibleRects([], whole: true)
        #expect(clip.clipMaskUpdateCount == 2)

        clip.setVisibleRects([], whole: true)
        #expect(clip.clipMaskUpdateCount == 2)

        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: Self.light, animated: false)
        let scrim = OverlayScrimView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        scope.root(scrim)
        scrim.updateLayer()
        let initialPaints = scrim.scrimPaintCount

        scrim.updateLayer()
        scrim.updateLayer()
        #expect(scrim.scrimPaintCount == initialPaints)

        scope.setOverride(ThemeSpec("dark"), input: Self.dark, animated: false)
        scrim.updateLayer()
        #expect(scrim.scrimPaintCount >= initialPaints)
    }
}
