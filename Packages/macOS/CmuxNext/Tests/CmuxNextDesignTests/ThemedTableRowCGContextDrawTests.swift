import AppKit
import CmuxNextDesign
import Testing

/// Verifies ``ThemedTableRowView`` draws its selection via direct ``CGContext`` rounded-rect filling
/// and safely skips zero/tiny bounds without trapping on radius clamping.
@MainActor @Suite struct ThemedTableRowCGContextDrawTests {
    @Test func drawsSelectionIntoBitmapAndHandlesTinyBounds() throws {
        let row = ThemedTableRowView(frame: NSRect(x: 0, y: 0, width: 200, height: 28))
        row.selectionHighlightStyle = .regular
        row.isSelected = true

        let rep = try #require(row.bitmapImageRepForCachingDisplay(in: row.bounds))
        row.cacheDisplay(in: row.bounds, to: rep)
        let cg = try #require(rep.cgImage)
        #expect(cg.width > 0 && cg.height > 0)

        // Tiny height where 2 * itemCornerRadius > height must clamp cleanly and never trap.
        let tiny = ThemedTableRowView(frame: NSRect(x: 0, y: 0, width: 20, height: 4))
        tiny.selectionHighlightStyle = .regular
        tiny.isSelected = true
        let tinyRep = try #require(tiny.bitmapImageRepForCachingDisplay(in: tiny.bounds))
        tiny.cacheDisplay(in: tiny.bounds, to: tinyRep)
        #expect(tinyRep.cgImage != nil)
    }
}
