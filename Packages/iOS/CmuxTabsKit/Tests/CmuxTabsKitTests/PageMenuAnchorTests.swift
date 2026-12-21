#if os(iOS)
@testable import CmuxTabsKit
import CoreGraphics
import Testing

/// I30: with the horizontal tabs, a browser's page menu opens from the address capsule in the
/// page's bottom row (the old bottom bar's leading page-menu glyph), and grows up from it.
struct PageMenuAnchorTests {
    /// The row's capsule on a 402 pt screen starts at 130: the 250 pt menu fits, so it grows
    /// from the capsule's own leading edge.
    @Test func theMenuGrowsFromTheRowsCapsule() {
        let anchor = CGRect(x: 130, y: 760, width: 182, height: 48)
        #expect(PageMenu.capsule(from: anchor, screenWidth: 402, menuWidth: 250) == anchor)
    }

    /// On a narrower screen the same capsule would put the menu past the trailing edge: it moves
    /// left to stay 8 pt in, keeping the capsule's height and line.
    @Test func aNarrowScreenKeepsTheMenuOnScreen() {
        let anchor = CGRect(x: 130, y: 700, width: 155, height: 48)
        let r = PageMenu.capsule(from: anchor, screenWidth: 375, menuWidth: 250)
        #expect(r.minX == 375 - 250 - 8)
        #expect(r.minY == anchor.minY && r.height == anchor.height)
        // Never past the leading edge either.
        #expect(PageMenu.capsule(from: anchor, screenWidth: 200, menuWidth: 250).minX == 8)
    }

    /// The bar's own menu and one opened from a row under the strip (a browser's address row on a
    /// wide window) drop down; one from a page's bottom row grows up.
    @Test func aRowNearTheTopDropsTheMenuDown() {
        #expect(PageMenu.dropsDown(from: nil, height: 951))
        #expect(PageMenu.dropsDown(from: CGRect(x: 20, y: 70, width: 300, height: 48), height: 669))
        #expect(!PageMenu.dropsDown(from: CGRect(x: 130, y: 760, width: 182, height: 48), height: 874))
    }
}
#endif
