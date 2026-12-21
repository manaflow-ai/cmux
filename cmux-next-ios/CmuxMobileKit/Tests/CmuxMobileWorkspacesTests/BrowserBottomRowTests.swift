#if os(iOS)
import CmuxTabsKit
import CmuxMobileDesign
import CoreGraphics
import SwiftUI
import Testing
@testable import CmuxMobileWorkspaces

/// I30 (Aziz, cmux INTERNAL build): with the horizontal tabs, a browser's ‹ › had moved to the
/// page's top left and the address spanned the bottom over the Keyboard button. The bottom row is
/// the old bottom bar's (11-22: 34 pt sides, 48 pt controls, 8 pt gaps, the back | forward capsule
/// 88 pt) with the Keyboard toggle where Tabs sat: `[‹ ›] [ address ] [⌨]`, one center line.
@Suite struct BrowserBottomRowTests {
    private let metrics = BrowserBottomRow.Metrics(TabsKitTheme.mobile.metrics)

    @Test func theRowIsTheOldBottomBarsRow() {
        // The old bar on a 402 pt screen: back | forward at 34, the capsule between, Tabs at 320.
        #expect(metrics.control == 48 && metrics.side == 34 && metrics.gap == 8 && metrics.historyWidth == 88)
        let row = metrics.frames(width: 402, history: true, keyboard: true)
        #expect(row.history == CGRect(x: 34, y: 0, width: 88, height: 48))
        #expect(row.keyboard == CGRect(x: 320, y: 0, width: 48, height: 48))
        #expect(row.address == CGRect(x: 130, y: 0, width: 182, height: 48))
    }

    @Test func allThreeShareOneCenterLineAndHeight() {
        for width: CGFloat in [375, 402, 440] {
            let row = metrics.frames(width: width, history: true, keyboard: true)
            let mids = [row.history!.midY, row.address.midY, row.keyboard!.midY]
            #expect(Set(mids).count == 1, "width \(width)")
            #expect(row.history!.height == 48 && row.address.height == 48 && row.keyboard!.height == 48)
            // Nothing overlaps: the address sits between them with the bar's gaps.
            #expect(row.address.minX - row.history!.maxX == 8 && row.keyboard!.minX - row.address.maxX == 8)
        }
    }

    /// I61 (Aziz's iPhone 16 Plus, dark, a 127.0.0.1 error page): the kit's ‹ › dock sat on the
    /// left end of the bottom address, so only ".1" of "127.0.0.1" showed. The row lays out all
    /// three itself: at every iPhone width, with or without ‹ › or Keyboard, nothing overlaps and
    /// everything stays on screen.
    @Test func nothingOverlapsAtAnyWidth() {
        for width in stride(from: CGFloat(320), through: 440, by: 1) {
            for (history, keyboard) in [(true, true), (true, false), (false, true), (false, false)] {
                let row = metrics.frames(width: width, history: history, keyboard: keyboard)
                let label = metrics.labelFrame(in: row.address, slots: true)
                #expect(row.address.width > 0 && label.width > 0, "width \(width)")
                #expect(row.address.minX >= metrics.side && row.address.maxX <= width - metrics.side, "width \(width)")
                for other in [row.history, row.keyboard].compactMap({ $0 }) {
                    #expect(other.intersection(row.address).isNull, "width \(width): \(other) overlaps \(row.address)")
                    #expect(other.minX >= 0 && other.maxX <= width, "width \(width)")
                }
                if let h = row.history { #expect(label.minX - h.maxX >= metrics.gap, "width \(width)") }
            }
        }
    }

    @Test func theAddressFlexesIntoWhatIsNotShown() {
        let none = metrics.frames(width: 402, history: false, keyboard: false)
        #expect(none.address == CGRect(x: 34, y: 0, width: 334, height: 48))
        let noHistory = metrics.frames(width: 402, history: false, keyboard: true)
        #expect(noHistory.address.minX == 34 && noHistory.address.maxX == 312)
    }

    /// The old bar's bottom edge was `max(safeBottom, 20)` above the screen's; the row rests on the
    /// home indicator's inset, so it adds what is left of 20 pt.
    @Test func theRowRestsWhereTheOldBarDid() {
        for safeBottom: CGFloat in [0, 20, 34] {
            let m = BrowserBottomRow.Metrics(TabsKitTheme.mobile.metrics, safeBottom: safeBottom)
            #expect(safeBottom + m.bottom == max(safeBottom, 20), "safe bottom \(safeBottom)")
        }
    }

    /// The address capsule is the old bar's: a 48 pt page-menu slot leading and reload trailing,
    /// the label in the middle; a placeholder has neither glyph and keeps half a slot each side.
    @Test func theAddressIsTheOldCapsule() {
        let address = metrics.frames(width: 402, history: true, keyboard: true).address
        let label = metrics.labelFrame(in: address, slots: true)
        #expect(label.minX == address.minX + 48 && label.maxX == address.maxX - 48)
        #expect(metrics.reloadWidth == 44)
        let placeholder = metrics.labelFrame(in: address, slots: false)
        #expect(placeholder.minX == address.minX + 24 && placeholder.maxX == address.maxX - 24)
        // The 16e's narrower row still leaves the host room between the glyphs.
        let narrow = metrics.frames(width: 390, history: true, keyboard: true).address
        #expect(metrics.labelFrame(in: narrow, slots: true).width >= 70)
    }

    /// The page ends where it ended above the old bar: 8 pt above the row's top, nothing under it.
    @Test func thePageEndsAboveTheRow() {
        for safeBottom: CGFloat in [0, 20, 34] {
            let insets = BrowserBottomRow.pageInsets(EdgeInsets(top: 120, leading: 0, bottom: safeBottom, trailing: 0),
                                                     metrics: TabsKitTheme.mobile.metrics)
            let m = BrowserBottomRow.Metrics(TabsKitTheme.mobile.metrics, safeBottom: safeBottom)
            // The row's top, from the screen's bottom: the home indicator's inset, the room under it, its height.
            let rowTop = safeBottom + m.bottom + m.control
            #expect(insets.bottom == rowTop + 8, "safe bottom \(safeBottom)")
            #expect(insets.top == 120)
        }
    }

    /// The streamed page's key bar puts Hide Keyboard on the toggle's spot.
    @Test func theKeyBarLinesUpWithTheToggle() {
        let controls = BrowserBottomRow.controls(TabsKitTheme.mobile.metrics)
        #expect(controls.size == 48 && controls.side == 34)
    }

    /// iPhone Duo's inner display (and iPad): Safari keeps its address field and ‹ › in a toolbar
    /// at the top there, so the row goes under the tab strip, lined up with the strip's 20 pt sides,
    /// with no room under it for a home indicator; a phone keeps it at the bottom.
    @Test func aWideWindowPutsTheRowUnderTheStrip() {
        #expect(WorkspaceTabAccessory.browserRowAtTop(.wide))
        #expect(!WorkspaceTabAccessory.browserRowAtTop(.phone))
        let top = BrowserBottomRow.Metrics(TabsKitTheme.mobile.metrics, safeBottom: 0, atTop: true)
        #expect(top.side == TabsKitTheme.mobile.metrics.topSideInset && top.bottom == 0 && top.control == 48)
        // The bottom row is unchanged.
        #expect(BrowserBottomRow.Metrics(TabsKitTheme.mobile.metrics, safeBottom: 0).side == 34)
    }

    /// Under the top row the page starts 8 pt below it and keeps the screen's bottom: nothing of
    /// it hides under the row, and no bottom row's room is taken.
    @Test func theTopRowMovesThePageDownNotUp() {
        let insets = EdgeInsets(top: 70, leading: 0, bottom: 20, trailing: 60)
        let top = BrowserBottomRow.topPageInsets(insets, metrics: TabsKitTheme.mobile.metrics)
        #expect(top.top == 70 + 48 + 8 && top.bottom == 20 && top.trailing == 60)
    }
}
#endif
