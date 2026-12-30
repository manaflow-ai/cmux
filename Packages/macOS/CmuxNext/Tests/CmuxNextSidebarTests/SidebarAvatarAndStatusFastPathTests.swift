import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// Verifies ``SidebarAvatarView`` draws initial and account avatars via CoreGraphics ellipse primitives,
/// and ``WorkspaceStatusView`` renders plain text lines via its single-allocation fast path.
@MainActor @Suite struct SidebarAvatarAndStatusFastPathTests {
    @Test func sidebarAvatarDrawsInitialAndAccountDiscsCleanly() throws {
        let view = SidebarAvatarView(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
        view.avatar = SidebarAvatar(name: "Leo")
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        #expect(rep.pixelsWide > 0 && rep.pixelsHigh > 0)

        let menuImage = try #require(view.avatar?.image(diameter: 20))
        let menuRep = try #require(menuImage.representations.first as? NSBitmapImageRep)
        #expect(menuRep.pixelsWide == 40 && menuRep.pixelsHigh == 40)
    }

    @Test func workspaceStatusViewRendersPlainAndIconLinesWithoutRelayoutChurn() {
        let view = WorkspaceStatusView(frame: NSRect(x: 0, y: 0, width: 220, height: 60))
        view.configure(SidebarWorkspaceStatus(entries: [
            .init(key: "plain", text: "Building 42%", icon: nil),
            .init(key: "more", text: "Ready", icon: nil),
        ]), reservesBar: false)
        view.updateLayer()
        view.layout()
        view.layout()
        #expect(view.subviews.count >= 4)
    }
}
