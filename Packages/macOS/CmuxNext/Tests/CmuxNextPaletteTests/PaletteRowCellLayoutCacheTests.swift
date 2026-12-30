import AppKit
@testable import CmuxNextPalette
import Testing

@MainActor
@Suite struct PaletteRowCellLayoutCacheTests {
    private func makeRow(id: String = "action:open", title: String = "Open Workspace", subtitle: String? = "Workspace path") -> PaletteRow {
        let item = PaletteItem(
            id: id,
            title: title,
            subtitle: subtitle,
            symbol: "command",
            primary: PaletteCommand(id: "cmd", title: title, effect: .perform {})
        )
        return PaletteRow(item: item, highlights: [], score: 100)
    }

    @Test func cachesRowAndCellLayoutKeysAndInvalidatesOnReconfigureOrResize() {
        _ = NSApplication.shared
        let rowView = PaletteTableRowView(frame: NSRect(x: 0, y: 0, width: 480, height: 36))
        rowView.layout()
        let firstRowKey = rowView.appliedLayoutKey
        #expect(firstRowKey != nil)
        rowView.layout()
        #expect(rowView.appliedLayoutKey == firstRowKey)

        rowView.frame = NSRect(x: 0, y: 0, width: 520, height: 36)
        rowView.layout()
        #expect(rowView.appliedLayoutKey != firstRowKey)

        let cell = PaletteRowCell(frame: NSRect(x: 0, y: 0, width: 480, height: 36))
        cell.configure(makeRow(), isSelected: false)
        cell.layout()
        let firstCellKey = cell.appliedLayoutKey
        let firstWellKey = cell.appliedWellPaintKey
        #expect(firstCellKey != nil)
        #expect(firstWellKey != nil)

        // Repeat steady-state layout hits the cache.
        cell.layout()
        #expect(cell.appliedLayoutKey == firstCellKey)

        // Reconfigure bumps layoutVersion and invalidates appliedLayoutKey until next layout.
        cell.configure(makeRow(title: "Close Tab", subtitle: "Current pane"), isSelected: true)
        #expect(cell.appliedLayoutKey == nil)
        cell.layout()
        #expect(cell.appliedLayoutKey != firstCellKey)
    }
}
