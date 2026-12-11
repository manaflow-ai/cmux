import Testing
@testable import CmuxNextSidebar

/// iPhone Use on the sidebar row: an agent driving a phone shows the drive indicator with the iPhone symbol.
@Suite struct SidebarPhoneDriveTests {
    @Test func phoneUseDrivesAPhone() {
        #expect(SidebarPresence.Activity.phoneUse.drive == .phone)
        #expect(SidebarPresence.Activity.computerUse.drive == .screen, "Computer Use keeps the screen")
        #expect(SidebarPresence.Activity.thinking.drive == nil)
        #expect(SidebarDriveKind.phone.symbol == "iphone")
    }
}
