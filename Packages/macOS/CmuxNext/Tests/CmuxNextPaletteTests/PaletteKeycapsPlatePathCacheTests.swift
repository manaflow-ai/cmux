import AppKit
@testable import CmuxNextPalette
import Testing

@MainActor @Suite("PaletteKeycapsView combined plate NSBezierPath cache")
struct PaletteKeycapsPlatePathCacheTests {
    private func render(_ view: PaletteKeycapsView) throws -> NSBezierPath {
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        return try #require(view.cachedPlatePath?.path)
    }

    @Test("reuses combined plate NSBezierPath across repeated draws and invalidates on style, height, or keycap change")
    func cachesCombinedPlatePath() throws {
        let view = PaletteKeycapsView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        view.keycaps = ["⌘", "K"]

        let first = try render(view)
        let second = try render(view)
        #expect(second === first)
        #expect(!first.isEmpty)

        view.outlined = true
        let outlined = try render(view)
        #expect(outlined !== first)
        #expect(outlined.lineWidth == 1)

        view.frame = NSRect(x: 0, y: 0, width: 120, height: 32)
        let taller = try render(view)
        #expect(taller !== outlined)

        view.keycaps = ["⌘", "⇧", "P"]
        let updated = try render(view)
        #expect(updated !== taller)
    }
}
