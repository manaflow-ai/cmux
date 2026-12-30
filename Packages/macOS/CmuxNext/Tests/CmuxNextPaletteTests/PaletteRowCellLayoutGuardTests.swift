import AppKit
@testable import CmuxNextPalette
import Testing

/// Verifies ``PaletteTableRowView`` and ``PaletteRowCell`` preserve exact layer/subview geometry
/// across repeated layout passes.
@MainActor @Suite struct PaletteRowCellLayoutGuardTests {
    @Test func paletteTableRowAndCellKeepStableFramesOnRepeatedLayout() {
        let row = PaletteTableRowView(frame: NSRect(x: 0, y: 0, width: 480, height: 36))
        row.layout()
        let fillFrame = row.fill.frame
        row.layout()
        #expect(row.fill.frame == fillFrame)

        let cell = PaletteRowCell(frame: NSRect(x: 0, y: 0, width: 480, height: 36))
        cell.layout()
        let firstFrames = cell.subviews.map(\.frame)
        cell.layout()
        #expect(cell.subviews.map(\.frame) == firstFrames)
    }
}
