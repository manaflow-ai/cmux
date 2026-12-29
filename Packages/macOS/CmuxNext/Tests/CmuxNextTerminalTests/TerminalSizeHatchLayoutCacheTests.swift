import AppKit
@testable import CmuxNextTerminal
import Testing

@MainActor @Suite struct TerminalSizeHatchLayoutCacheTests {
    @Test func skipsRedundantPathUpdatesWhenGridAndBoundsAreUnchanged() throws {
        let view = TerminalSizeHatchView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let grid = CGRect(x: 0, y: 12, width: 388, height: 288)

        view.show(grid: grid)
        let first = try #require(view.lastLaidOut)
        #expect(first.grid == grid)
        #expect(first.bounds == view.bounds)
        #expect(!view.isHidden)

        view.show(grid: grid)
        let second = try #require(view.lastLaidOut)
        #expect(second.grid == grid)
        #expect(second.bounds == view.bounds)

        view.show(grid: nil)
        #expect(view.lastLaidOut == nil)
        #expect(view.isHidden)

        view.show(grid: grid)
        #expect(view.lastLaidOut?.grid == grid)
        #expect(!view.isHidden)
    }
}
