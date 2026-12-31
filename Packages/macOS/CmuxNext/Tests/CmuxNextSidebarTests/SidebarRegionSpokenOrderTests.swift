import AppKit
@testable import CmuxNextSidebar
import Testing

/// A band speaks its items in the order it draws them, also after a drag reordered them.
///
/// Driven in the running app (2026-12-08): the last of three pinned workspaces dragged to the first place. The band
/// drew the new order and its accessible children stayed in the old one, because an item's view is added once and
/// only moved afterwards: the subviews keep the order they were made in.
@MainActor @Suite struct SidebarRegionSpokenOrderTests {
    private static func content(_ order: [String]) -> SidebarRegionView.Content {
        let items = order.map { LayoutItem(id: LayoutItemID("itm_\($0)"), ref: .url("https://cmux.com/\($0)")) }
        var infos: [LayoutItemID: SidebarItemInfo] = [:]
        for (item, name) in zip(items, order) { infos[item.id] = SidebarItemInfo(title: name, symbol: "textformat") }
        let section = LayoutSection(id: LayoutSectionID("sec_pinned"), region: .top, items: items)
        return SidebarRegionView.Content(sections: [section], infos: infos, collapsed: [], look: SidebarSectionTunables.currentLook,
                                         metrics: .standard, drawsLines: false)
    }

    /// The labels of the region's accessible children, in the order it hands them out.
    private static func spoken(_ region: SidebarRegionView) -> [String] {
        (region.accessibilityChildren() ?? []).compactMap { ($0 as? NSView)?.accessibilityLabel() }
    }

    /// The same labels in the order the items are drawn (top to bottom).
    private static func drawn(_ region: SidebarRegionView, _ order: [String]) -> [String] {
        order.compactMap { name in region.itemView(LayoutItemID("itm_\(name)")).map { (name, $0.frame.minY) } }
            .sorted { $0.1 < $1.1 }.map(\.0)
    }

    @Test(arguments: [["c", "a", "b"], ["b", "c", "a"], ["c", "b", "a"]])
    func theChildrenFollowTheDrawnOrderAfterAReorder(_ reordered: [String]) throws {
        let region = SidebarRegionView(region: .top)
        region.frame = NSRect(x: 0, y: 0, width: 240, height: 200)
        region.update(Self.content(["a", "b", "c"]), width: 240)
        try #require(Self.drawn(region, ["a", "b", "c"]) == ["a", "b", "c"], "the fixture draws three items, one under another")
        #expect(Self.spoken(region) == ["a", "b", "c"])

        region.update(Self.content(reordered), width: 240)

        try #require(Self.drawn(region, reordered) == reordered, "the band draws the new order")
        #expect(Self.spoken(region) == reordered, "the band still speaks its items in the order their views were made in")
    }
}
