import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// Lawrence 2026-12-08: "pinned workspaces have ... and on hover it doesnt marquee, different from normal workspaces
/// which have fade and no ... and marquee properly, fix for workspace groups (and pinned workspace groups) properly
/// too". A pinned row's title and a group header's name drew through a truncating label (an ellipsis, no hover
/// scroll). Both now draw through the workspace title's `MarqueeLabel`: the label that ellipsized draws nothing, and
/// a long name reads as clipped (faded, scrollable) on the same baseline.
@MainActor @Suite(.serialized) struct PinnedAndGroupTitleMarqueeTests {
    static let long = "Optimizing New Tab Page performance for every profile and window"

    @Test func aPinnedRowsLongTitleFadesInsteadOfEllipsizing() {
        let row = SidebarItemRowView(frame: NSRect(x: 0, y: 0, width: 220, height: 28))
        var info = SidebarItemInfo(title: Self.long, symbol: "circle")
        info.leadingPin = true
        info.textOnly = true
        row.configure(info, style: .builtIn)
        row.layoutSubtreeIfNeeded()
        let marquee = row.titleMarquee.label
        #expect(!marquee.isHidden, "the pinned row's title has no marquee label")
        #expect(row.title.alphaValue == 0, "the ellipsizing label still draws under the marquee")
        #expect(marquee.stringValue == Self.long)
        #expect(marquee.isTruncated, "a long pinned title does not read as clipped (no fade, no hover scroll)")
        #expect(marquee.frame.minX >= row.pin.frame.maxX, "the title starts over the pin at \(marquee.frame)")
    }

    @Test func aPinnedTilesCaptionKeepsItsCenteredLabel() {
        let row = SidebarItemRowView(frame: NSRect(x: 0, y: 0, width: 72, height: 72))
        row.configure(SidebarItemInfo(title: Self.long, symbol: "circle"), style: .favorite)
        row.layoutSubtreeIfNeeded()
        #expect(row.titleMarquee.label.isHidden, "a tile's centered caption took the marquee")
        #expect(row.title.alphaValue == 1, "a tile's caption draws nothing")
    }

    @Test func aGroupHeadersLongNameFadesInsteadOfEllipsizing() {
        for pinned in [false, true] {
            let id = GroupID("grp_marquee")
            let header = GroupHeaderRowView(key: .group(id))
            header.frame = NSRect(x: 0, y: 0, width: 200, height: 28)
            var group = CmuxNextSidebar.SidebarGroup(id: id, name: Self.long, custom: nil, workspaces: [])
            group.isPinned = pinned
            let row = SidebarRow(key: .group(id), y: 0, height: 28, section: .pinned, group: id,
                                 siblingIndex: 0, parentIndex: nil, isLastInGroup: false, isCollapsed: false,
                                 childCount: 2, groupColor: nil)
            header.configure(group, row: row, details: GroupHeaderDetails(), animated: false)
            header.layoutSubtreeIfNeeded()
            let marquee = header.nameMarquee.label
            let label = pinned ? "pinned group" : "group"
            #expect(!marquee.isHidden, "the \(label)'s name has no marquee label")
            #expect(header.name.alphaValue == 0, "the \(label)'s ellipsizing name still draws")
            #expect(marquee.isTruncated, "the \(label)'s long name does not read as clipped")
        }
    }
}
