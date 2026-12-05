#if os(iOS)
@testable import CmuxTabsKit
import CoreGraphics
import Testing

/// The tab drawer's frame, measured from Slack's channel menu (recording 2026-12-04): 8 pt in from
/// both sides on a phone, its top at the chip's top; a readable width, centered on the chip, when
/// the screen is wide, and clear of the notch.
struct DrawerGeometryTests {
    private let chip = CGRect(x: 110, y: 62, width: 182, height: 42)

    @Test func aPortraitPhoneGetsAFullWidthCardFromTheChipsTop() {
        let g = DrawerGeometry.make(anchor: chip, screen: CGSize(width: 402, height: 874), contentHeight: 400,
                                    topLimit: 67, bottomLimit: 874 - 34 - 8)
        #expect(g.frame.minX == 8 && g.frame.width == 402 - 16)
        #expect(g.frame.minY == chip.minY && g.frame.height == 400)
    }

    @Test func aTallMenuStopsAboveTheHomeIndicatorAndScrolls() {
        let g = DrawerGeometry.make(anchor: chip, screen: CGSize(width: 402, height: 874), contentHeight: 2000,
                                    topLimit: 67, bottomLimit: 874 - 34 - 8)
        #expect(g.frame.maxY == 874 - 34 - 8)
    }

    @Test func aLandscapePhoneKeepsAReadableWidthClearOfTheNotch() {
        let screen = CGSize(width: 874, height: 402)
        let g = DrawerGeometry.make(anchor: CGRect(x: 346, y: 20, width: 182, height: 42), screen: screen,
                                    safeLeading: 62, safeTrailing: 62, contentHeight: 300, topLimit: 16, bottomLimit: 402 - 21 - 8)
        #expect(g.frame.width == DrawerGeometry.maxWidth)
        #expect(g.frame.midX == 437)
        #expect(g.frame.minX >= 62 + DrawerGeometry.inset && g.frame.maxX <= 874 - 62 - DrawerGeometry.inset)
        #expect(g.frame.maxY <= 402 - 21 - 8)
    }

    @Test func aNarrowLandscapeWidthShrinksToTheSafeArea() {
        let g = DrawerGeometry.make(anchor: CGRect(x: 300, y: 20, width: 182, height: 42), screen: CGSize(width: 667, height: 375),
                                    safeLeading: 60, safeTrailing: 60, contentHeight: 200, topLimit: 16, bottomLimit: 340)
        #expect(g.frame.minX == 68 && g.frame.maxX == 667 - 68)
    }

    @Test func aBottomBarsCardGrowsUpFromItsCapsule() {
        let capsule = CGRect(x: 90, y: 780, width: 222, height: 48)
        let g = DrawerGeometry.make(anchor: capsule, screen: CGSize(width: 402, height: 874), contentHeight: 300, topLimit: 67, bottomLimit: nil)
        #expect(g.frame.maxY == capsule.maxY && g.frame.height == 300)
    }

    @Test func quickActionsOnlyWhenTheFirstGroupHasMoreRows() {
        #expect(DrawerGeometry.quickCount(firstGroup: 0) == 0)
        #expect(DrawerGeometry.quickCount(firstGroup: 3) == 0)
        #expect(DrawerGeometry.quickCount(firstGroup: 4) == 3)
        #expect(DrawerGeometry.quickCount(firstGroup: 9) == 3)
    }
}
#endif
