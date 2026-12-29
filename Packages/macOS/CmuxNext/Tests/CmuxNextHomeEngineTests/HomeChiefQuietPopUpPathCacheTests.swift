import AppKit
@testable import CmuxNextHomeEngine
import Testing

@MainActor @Suite("HomeChiefQuietPopUpButton path caches")
struct HomeChiefQuietPopUpPathCacheTests {
    @Test("reuses pill and stroke NSBezierPaths across repeated draws and invalidates on geometry change")
    func cachesPillAndStrokePaths() {
        let button = HomeChiefQuietPopUpButton(frame: NSRect(x: 0, y: 0, width: 120, height: 28), pullsDown: false)
        let rect = NSRect(x: 1, y: 1, width: 118, height: 26)

        let pill1 = button.pillPath(for: rect, radius: 6)
        let pill2 = button.pillPath(for: rect, radius: 6)
        #expect(pill2 === pill1)

        let pillResized = button.pillPath(for: NSRect(x: 1, y: 1, width: 140, height: 26), radius: 6)
        #expect(pillResized !== pill1)

        let stroke1 = button.strokePath(for: rect, borderWidth: 0.5, radius: 6)
        let stroke2 = button.strokePath(for: rect, borderWidth: 0.5, radius: 6)
        #expect(stroke2 === stroke1)
        #expect(stroke1.lineWidth == 0.5)

        let strokeThick = button.strokePath(for: rect, borderWidth: 1.0, radius: 6)
        #expect(strokeThick !== stroke1)
        #expect(strokeThick.lineWidth == 1.0)
    }
}
