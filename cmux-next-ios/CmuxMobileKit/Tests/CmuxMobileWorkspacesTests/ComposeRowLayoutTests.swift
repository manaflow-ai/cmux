#if os(iOS)
import CmuxMobileDesign
import CoreGraphics
import Testing
@testable import CmuxMobileWorkspaces

/// Aziz, 2026-12-22: the compose button is as large as the tab bar's Search button and aligns with it.
@Suite struct ComposeRowLayoutTests {
    private func button(_ row: ComposeRowLayout, in room: CGRect) -> CGRect {
        CGRect(x: room.maxX - row.side - row.size, y: room.maxY - row.bottom - row.size, width: row.size, height: row.size)
    }

    /// A phone's bar under the list: one center line down the screen, the usual gap above the bar.
    @Test func overSearchItSharesItsSizeAndCenterLine() {
        let room = CGRect(x: 0, y: 116, width: 440, height: 757)
        let search = CGRect(x: 357, y: 873, width: 62, height: 62)
        let row = ComposeRowLayout(search: search, room: room)
        let button = button(row, in: room)
        #expect(button.size == search.size)
        #expect(button.midX == search.midX)
        #expect(row.bottom == ComposeRowLayout.gap)
    }

    /// The bar on a rail beside the list (a folded phone): one center line across the screen, and
    /// the usual margin to the list's side.
    @Test func besideSearchItIsLevelWithIt() {
        let room = CGRect(x: 0, y: 0, width: 375, height: 630)
        let search = CGRect(x: 385, y: 592, width: 48, height: 48)
        let row = ComposeRowLayout(search: search, room: room)
        let button = button(row, in: room)
        #expect(button.size == search.size)
        #expect(button.midY == search.midY)
        #expect(row.side == ComposeRowLayout().side)
    }

    /// Search under another column (an unfolded phone upright): only the size is shared.
    @Test func searchUnderAnotherColumnGivesOnlyItsSize() {
        let row = ComposeRowLayout(search: CGRect(x: 462, y: 850, width: 62, height: 62), room: CGRect(x: 0, y: 0, width: 230, height: 840))
        #expect(row == ComposeRowLayout())
    }

    @Test func rightToLeftMirrors() {
        let room = CGRect(x: 0, y: 116, width: 440, height: 757)
        #expect(ComposeRowLayout(search: CGRect(x: 21, y: 873, width: 62, height: 62), room: room, leftToRight: false).side == 21)
    }

    /// The list's last row scrolls clear of the row at any size.
    @Test func theListLeavesTheRowsRoom() {
        #expect(ComposeRowLayout.room(search: nil) == 74)
        #expect(ComposeRowLayout.room(search: CGRect(x: 0, y: 0, width: 48, height: 48)) == 60)
    }

    /// Search drawn inline, as one more tab, is no circle to match.
    @MainActor @Test func onlyACircleIsMatched() {
        let place = SearchButtonPlace()
        place.report(CGRect(x: 300, y: 800, width: 90, height: 49))
        #expect(place.frame == nil)
        place.report(CGRect(x: 357, y: 873, width: 62, height: 62))
        #expect(place.frame?.width == 62)
    }
}
#endif
