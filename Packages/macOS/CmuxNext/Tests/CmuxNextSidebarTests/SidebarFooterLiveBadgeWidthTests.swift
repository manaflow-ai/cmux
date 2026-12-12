import CoreGraphics
@testable import CmuxNextSidebar
import Testing

/// The footer's quiet mark (Swift live mode's, a DEV build's commit and branch) is cut to the room it has instead of
/// vanishing: a DEV build's line is wider than a default sidebar's footer, and a zero frame hid it.
@Suite struct SidebarFooterLiveBadgeWidthTests {
    @Test func aMarkThatFitsKeepsItsWidth() {
        #expect(SidebarFooterBand.liveBadgeWidth(fitting: 80, room: 120) == 80)
    }

    @Test func aWideMarkIsCutToTheRoom() {
        #expect(SidebarFooterBand.liveBadgeWidth(fitting: 320, room: 150.6) == 150)
    }

    @Test func tooLittleRoomHidesIt() {
        #expect(SidebarFooterBand.liveBadgeWidth(fitting: 320, room: SidebarFooterBand.minimumLiveBadgeWidth - 1) == 0)
    }
}
