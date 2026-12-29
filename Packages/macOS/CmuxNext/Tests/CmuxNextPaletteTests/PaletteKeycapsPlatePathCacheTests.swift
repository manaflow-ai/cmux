import AppKit
@testable import CmuxNextPalette
import Testing

@MainActor @Suite("PaletteKeycapsView combined plate NSBezierPath cache")
struct PaletteKeycapsPlatePathCacheTests {
    @Test("reuses combined plate NSBezierPath across repeated draws and invalidates on style, height, or keycap change")
    func cachesCombinedPlatePath() throws {
        let view = PaletteKeycapsView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        view.keycaps = ["⌘", "K"]

        let first = try #require(view.platePathForCurrentBounds())
        let second = try #require(view.platePathForCurrentBounds())
        #expect(second === first)
        #expect(!first.isEmpty)

        view.outlined = true
        let outlined = try #require(view.platePathForCurrentBounds())
        #expect(outlined !== first)
        #expect(outlined.lineWidth == 1)

        view.frame = NSRect(x: 0, y: 0, width: 120, height: 32)
        let taller = try #require(view.platePathForCurrentBounds())
        #expect(taller !== outlined)

        view.keycaps = ["⌘", "⇧", "P"]
        let updated = try #require(view.platePathForCurrentBounds())
        #expect(updated !== taller)
    }
}
