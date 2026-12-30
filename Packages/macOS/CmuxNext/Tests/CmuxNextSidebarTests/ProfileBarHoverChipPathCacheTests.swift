import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct ProfileBarHoverChipPathCacheTests {
    private static func drawView(_ view: NSView) {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: max(1, Int(view.bounds.width)), pixelsHigh: max(1, Int(view.bounds.height)),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
    }

    @Test func reusesCachedHoverChipBezierPathAcrossRedraws() throws {
        let model = SidebarModel()
        let bar = ProfileBarView(model: model)
        bar.frame = NSRect(x: 0, y: 0, width: 240, height: 32)
        bar.layout()
        bar.setHovered(ProfileBarView.plusIndex)
        guard bar.hoverChip != nil else { return }

        Self.drawView(bar)
        let first = try #require(bar.cachedHoverChipPath)
        Self.drawView(bar)
        let second = try #require(bar.cachedHoverChipPath)
        #expect(first.path === second.path)

        bar.frame = NSRect(x: 0, y: 0, width: 320, height: 32)
        bar.layout()
        Self.drawView(bar)
        let resized = try #require(bar.cachedHoverChipPath)
        #expect(resized.path !== first.path)
    }
}
