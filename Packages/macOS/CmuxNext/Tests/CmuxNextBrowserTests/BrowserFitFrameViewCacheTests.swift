import AppKit
import CmuxNextDesign
@testable import CmuxNextBrowser
import Testing

@MainActor @Suite struct BrowserFitFrameViewCacheTests {
    private func render(_ view: NSView) {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: max(1, Int(view.bounds.width)),
            pixelsHigh: max(1, Int(view.bounds.height)),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        guard let rep, let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
    }

    @Test func cachesBarLayoutEdgePathAndResolvedThemeColors() {
        let view = BrowserFitFrameView()
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 420)
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var colorApplies = 0
        var barLayouts = 0
        var edgeBuilds = 0
        view.onApplyColors = { colorApplies += 1 }
        view.onLayoutBar = { barLayouts += 1 }
        view.onBuildEdgePath = { edgeBuilds += 1 }

        let presented = CGRect(x: 40, y: 36, width: 560, height: 360)
        view.update(emulation: nil, presented: presented, layout: CGSize(width: 1440, height: 900), scale: 0.5)
        #expect(barLayouts == 1)

        // Repeat update & layout at identical geometry skips sizeToFit/frame churn and color rewrites.
        let afterLightColors = colorApplies
        view.update(emulation: nil, presented: presented, layout: CGSize(width: 1440, height: 900), scale: 0.5)
        view.layout()
        view.viewDidChangeEffectiveAppearance()
        #expect(barLayouts == 1)
        #expect(colorApplies == afterLightColors)

        // Repeat draw at identical presented rect reuses cached edge bezier path.
        render(view)
        render(view)
        #expect(edgeBuilds == 1)

        // Theme switch invalidates ThemeKey once while keeping cached edge path.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == afterLightColors + 1)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == afterLightColors + 1)
        render(view)
        #expect(edgeBuilds == 1)

        // New presented rect invalidates bar layout and edge path once.
        let wider = CGRect(x: 20, y: 36, width: 600, height: 360)
        view.update(emulation: nil, presented: wider, layout: CGSize(width: 1440, height: 900), scale: 0.5)
        #expect(barLayouts == 2)
        render(view)
        #expect(edgeBuilds == 2)
    }
}
