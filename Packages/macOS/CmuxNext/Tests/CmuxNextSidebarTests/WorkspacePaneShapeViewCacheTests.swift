import AppKit
import CmuxNextDesign
import CmuxNextIcons
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct WorkspacePaneShapeViewCacheTests {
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

    private func stubImage() -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: 12,
            height: 12,
            bitsPerComponent: 8,
            bytesPerRow: 48,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        return ctx.makeImage()
    }

    @Test func cachesTilePathsAndTintedIconImagesAcrossDrawsAndThemeSwitches() {
        let view = WorkspacePaneShapeView()
        view.frame = NSRect(x: 0, y: 0, width: 220, height: 64)
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var tileBuilds = 0
        var iconBuilds = 0
        let sample = stubImage()
        view.onBuildTilePaths = { tileBuilds += 1 }
        view.resolveIconCGImage = { _, _, _, _ in
            iconBuilds += 1
            return sample
        }

        view.shape = .split(
            axis: .horizontal,
            ratio: 0.5,
            .pane(.init(kind: .terminal, focused: true)),
            .pane(.init(kind: .terminal, focused: false))
        )

        render(view)
        #expect(tileBuilds == 1)
        // Both terminal panes share one cached tinted icon CGImage.
        #expect(iconBuilds == 1)

        // Repeat draw at identical bounds and theme hits both tile path and icon caches.
        render(view)
        #expect(tileBuilds == 1)
        #expect(iconBuilds == 1)

        // Theme switch re-renders tinted icon once while reusing cached tile paths.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        render(view)
        #expect(tileBuilds == 1)
        #expect(iconBuilds == 2)
        render(view)
        #expect(iconBuilds == 2)

        // Bounds resize rebuilds tile paths once while reusing cached dark-theme icon.
        view.frame = NSRect(x: 0, y: 0, width: 260, height: 64)
        render(view)
        #expect(tileBuilds == 2)
        #expect(iconBuilds == 2)
    }
}
