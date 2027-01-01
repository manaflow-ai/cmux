import AppKit
@testable import CmuxNextPalette
import Testing

@MainActor @Suite struct PaletteScopeAndTogglePathCacheTests {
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

    @Test func scopeBarAndToggleBadgeReuseCachedRoundedRectPaths() throws {
        let scope = PaletteScopeBarView(frame: NSRect(x: 0, y: 0, width: 420, height: 34))
        scope.layout()
        Self.drawView(scope)
        let firstTrack = try #require(scope.cachedTrackPath)
        Self.drawView(scope)
        let secondTrack = try #require(scope.cachedTrackPath)
        #expect(firstTrack.path === secondTrack.path)

        scope.frame = NSRect(x: 0, y: 0, width: 480, height: 34)
        scope.layout()
        Self.drawView(scope)
        let resizedTrack = try #require(scope.cachedTrackPath)
        #expect(resizedTrack.path !== firstTrack.path)

        let badge = PaletteToggleBadgeView(frame: NSRect(x: 0, y: 0, width: 44, height: 22))
        badge.style = .wordPill
        badge.isOn = true
        Self.drawView(badge)
        let firstPill = try #require(badge.cachedPillPath)
        Self.drawView(badge)
        let secondPill = try #require(badge.cachedPillPath)
        #expect(firstPill.path === secondPill.path)

        badge.frame = NSRect(x: 0, y: 0, width: 56, height: 22)
        Self.drawView(badge)
        let resizedPill = try #require(badge.cachedPillPath)
        #expect(resizedPill.path !== firstPill.path)
    }
}
