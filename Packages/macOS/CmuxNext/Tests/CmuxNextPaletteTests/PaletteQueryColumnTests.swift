import AppKit
@testable import CmuxNextPalette
import Testing

/// At the root the query starts on the rows' title column (x 50 at Default): an empty scope-chip row left its gap and
/// pushed the query 12 pt right of the titles (Lucas 2026-12-08).
@MainActor @Suite struct PaletteQueryColumnTests {
    @Test func theRootQueryStartsOnTheTitleColumn() {
        let bar = PaletteSearchBar(frame: NSRect(x: 0, y: 0, width: 750, height: PaletteLayout.searchHeight))
        bar.update(query: "", placeholder: "Search for commands...", chips: [], rootTitle: "Commands", style: .token,
                   keywordHint: nil, isLoading: false)
        bar.layoutSubtreeIfNeeded()
        let titleColumn = PaletteLayout.horizontalPadding + PaletteLayout.iconBox + PaletteLayout.iconGap
        // The field's frame starts its editor's 2 pt line fragment padding before the text.
        #expect(abs(bar.field.frame.minX + 2 - titleColumn) < 0.5)
    }
}
