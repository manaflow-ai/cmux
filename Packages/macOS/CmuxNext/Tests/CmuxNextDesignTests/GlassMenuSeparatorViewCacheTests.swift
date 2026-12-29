import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct GlassMenuSeparatorViewCacheTests {
    private func drawOffscreen(_ view: NSView) {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 80, pixelsHigh: 16,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
    }

    @Test func cachesResolvedSeparatorFillColorAndInvalidatesOnThemeChange() {
        _ = NSApplication.shared
        let view = GlassMenuSeparatorView(inkShare: 0.65)
        view.frame = NSRect(x: 0, y: 0, width: 80, height: 11)
        var resolves = 0
        view.onResolveFillColor = { resolves += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        drawOffscreen(view)
        #expect(resolves == 1)
        drawOffscreen(view)
        #expect(resolves == 1)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        drawOffscreen(view)
        #expect(resolves == 2)
        drawOffscreen(view)
        #expect(resolves == 2)
    }
}
