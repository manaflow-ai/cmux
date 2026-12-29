import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct SidebarAvatarViewCacheTests {
    private func render(_ view: NSView) {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: max(1, Int(view.bounds.width * 2)),
            pixelsHigh: max(1, Int(view.bounds.height * 2)),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        rep?.size = view.bounds.size
        guard let rep, let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
    }

    @Test func cachesInitialInkAcrossDrawsAndInvalidatesOnAppearanceAndBackingChanges() {
        let view = SidebarAvatarView(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var inkMeasures = 0
        view.measureInitialInkMidX = { initial, font in
            inkMeasures += 1
            return (initial as NSString).boundingRect(
                with: .zero,
                options: [.usesLineFragmentOrigin, .usesDeviceMetrics],
                attributes: [.font: font]
            ).midX
        }

        view.avatar = SidebarAvatar(name: "Ada", initial: "A", color: nil, imageData: nil, email: nil)
        render(view)
        #expect(inkMeasures == 1)

        // Repeat draw at identical bounds and initial reuses cached ink measurement.
        render(view)
        #expect(inkMeasures == 1)

        // Theme switch marks needsDisplay while reusing cached ink measurement on redraw.
        view.needsDisplay = false
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(view.needsDisplay)
        render(view)
        #expect(inkMeasures == 1)

        // Backing change marks needsDisplay while keeping cached initial ink measurement.
        view.needsDisplay = false
        view.viewDidChangeBackingProperties()
        #expect(view.needsDisplay)
        view.frame = NSRect(x: 0, y: 0, width: 36, height: 36)
        render(view)
        #expect(inkMeasures == 1)
    }
}
