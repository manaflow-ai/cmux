#if os(iOS)
import CmuxTabsKit
import CoreGraphics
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

    /// The streamed page's key bar puts Hide Keyboard on the toggle's spot.
    @Test func theKeyBarLinesUpWithTheToggle() {
        let controls = BrowserBottomRow.controls(TabsKitTheme.mobile.metrics)
        #expect(controls.size == 48 && controls.side == 34)
    }
}
#endif
