import AppKit
@testable import CmuxNextSidebar
import Testing

/// One pin per pinned tile (Lucas 2026-12-01: "lets also only have 1 pin icon here, so that when the user pins a
/// workspace, the pin slides to the left, and that becomes the way that they can unpin"). The leading pin is the
/// tile's Unpin (`SidebarPinToggle`), so the hover controls add no second Unpin beside the ⋮. A tile that draws no
/// leading pin keeps that Unpin: it has no other.
@MainActor @Suite(.serialized)
struct SidebarTileOnePinTests {
    static func tile(leadingPin: Bool) -> SidebarItemRowView {
        let view = SidebarItemRowView(frame: NSRect(x: 0, y: 0, width: 240, height: 28))
        var info = SidebarItemInfo(title: "Workspace", symbol: "terminal")
        info.workspace = CmuxNextSidebar.WorkspaceID("ws")
        info.textOnly = true
        info.leadingPin = leadingPin
        view.onMore = {}
        view.onUnpin = {}
        view.isPinned = { true }
        view.configure(info, style: .list)
        view.showsMenu = true // reveals the hover controls as the pointer does
        view.layoutSubtreeIfNeeded()
        return view
    }

    @Test func aTileWithItsLeadingPinShowsNoSecondUnpin() throws {
        let view = Self.tile(leadingPin: true)
        #expect(view.pinSquareFrame != nil, "the tile draws no leading pin")
        let toggle = try #require(view.pinToggle, "the leading pin is no Unpin")
        #expect(!toggle.button.isHidden, "the leading pin's Unpin is hidden")
        #expect(view.hoverUnpin?.isHidden != false, "a second Unpin shows beside the ⋮")
        #expect(view.hoverMore.map { !$0.isHidden } == true, "no ⋮ on the revealed tile")
    }

    @Test func aTileWithNoLeadingPinKeepsItsUnpin() {
        let view = Self.tile(leadingPin: false)
        #expect(view.pinSquareFrame == nil, "the tile draws a leading pin")
        #expect(view.hoverUnpin.map { !$0.isHidden } == true, "the tile with no leading pin has no Unpin")
    }
}
