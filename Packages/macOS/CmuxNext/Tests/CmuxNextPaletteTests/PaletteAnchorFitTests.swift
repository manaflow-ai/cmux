import AppKit
@testable import CmuxNextPalette
import Testing

/// Leo, 2026-12-10, of the wallpaper folder picker in Settings: "it just ates the whole thing." The picker
/// opened at the command palette's full size (750 pt wide) centered on the window, over the chat and the
/// Settings pane both. An anchored open (a picker a pane asked for) now fits its pane: the card is never
/// wider or taller than the pane less its inset, never smaller than ``PaletteLayout/minimumFit``, and an
/// unanchored open (Cmd-K) keeps today's size.
@MainActor @Suite struct PaletteAnchorFitTests {
    @Test func anAnchoredCardFitsItsPane() {
        let none = PaletteExperiments()
        // A Settings pane beside a chat in a 1100 by 720 window.
        let pane = CGSize(width: 440, height: 720)
        let limit = PaletteLayout.fit(anchor: pane)
        #expect(PaletteLayout.width(none, limit: limit) <= pane.width)
        #expect(PaletteLayout.width(none, limit: limit) < PaletteLayout.width(none))
        #expect(PaletteLayout.listWidth(none, limit: limit) == PaletteLayout.width(none, limit: limit))
        #expect(PaletteLayout.height(none, limit: limit) <= pane.height)
        #expect(PaletteLayout.windowSize(none, limit: limit).width
            == PaletteLayout.width(none, limit: limit) + 2 * PaletteLayout.shadowMargin)
    }

    @Test func aShortPaneShortensTheListNotTheFieldOrFoot() {
        let none = PaletteExperiments()
        let limit = PaletteLayout.fit(anchor: CGSize(width: 900, height: 420))
        let height = PaletteLayout.height(none, limit: limit)
        #expect(height <= max(PaletteLayout.minimumFit.height, 420 - 2 * PaletteLayout.fitInset))
        #expect(PaletteLayout.listHeight(none, limit: limit) >= 4 * PaletteLayout.rowHeight)
        #expect(PaletteLayout.bodyHeight(none, limit: limit) - PaletteLayout.listHeight(none, limit: limit) == PaletteLayout.footerHeight)
    }

    @Test func aTinyPaneKeepsTheMinimumAndNoLimitKeepsTodaysCard() {
        let none = PaletteExperiments()
        let tiny = PaletteLayout.fit(anchor: CGSize(width: 120, height: 90))
        #expect(tiny == PaletteLayout.minimumFit)
        #expect(PaletteLayout.width(none, limit: nil) == PaletteLayout.width(none))
        #expect(PaletteLayout.height(none, limit: nil) == PaletteLayout.height(none))
        #expect(PaletteLayout.windowSize(none, limit: nil) == PaletteLayout.windowSize(none))
        // A wide, tall pane never grows the card past its full size.
        let huge = PaletteLayout.fit(anchor: CGSize(width: 3000, height: 2000))
        #expect(PaletteLayout.windowSize(none, limit: huge) == PaletteLayout.windowSize(none))
    }
}
