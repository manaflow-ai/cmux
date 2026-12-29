import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct SidebarRailViewCacheTests {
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

    @Test func cachesTickBezierPathsAcrossDrawsAndThemeSwitches() {
        let model = SidebarModel()
        let rail = SidebarRailView()
        rail.frame = NSRect(x: 0, y: 0, width: 28, height: 320)
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(rail)

        var pathBuilds = 0
        rail.onBuildTickPaths = { pathBuilds += 1 }
        rail.bind(model)

        render(rail)
        #expect(pathBuilds == 1)

        // Repeat draw at identical layout, width, and edge reuses cached tick paths.
        render(rail)
        #expect(pathBuilds == 1)

        // Theme switch redraws with updated colors while keeping cached tick paths.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        render(rail)
        #expect(pathBuilds == 1)

        // Flipping trailing edge alignment invalidates cached tick paths once.
        rail.hugsTrailingEdge = true
        render(rail)
        #expect(pathBuilds == 2)
        render(rail)
        #expect(pathBuilds == 2)

        // Width change invalidates cached tick paths once.
        rail.frame = NSRect(x: 0, y: 0, width: 34, height: 320)
        render(rail)
        #expect(pathBuilds == 3)
    }
}
