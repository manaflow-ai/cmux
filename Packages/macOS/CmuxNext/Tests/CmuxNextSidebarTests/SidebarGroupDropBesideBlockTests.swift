import CoreGraphics
@testable import CmuxNextSidebar
import Testing

/// A dragged group lands beside a band's items. Aziz 2026-12-07: "amongst pinned workspaces and workspace groups at
/// the top i should be able to reorder the pinned rows amongst each other in any way i want"; a pinned group dragged
/// above the pinned workspaces flew back, because the block row that draws them took no drop on either side
/// (`SidebarGroupDrag.side`). Before the fix both sides of a block row answered nil.
@MainActor struct SidebarGroupDropBesideBlockTests {
    static let band = SectionID.custom("sec_pinned")

    static func doc() -> SidebarDocDrag {
        SidebarDocDrag(item: { key in
            switch key {
            case let .workspace(id): "w_\(id.rawValue)"
            case let .group(group): "g_\(group.rawValue)"
            default: nil
            }
        }, section: { _ in "sec_pinned" }, begin: { _ in [:] }, drop: { _, _ in })
    }

    static func block(_ key: SidebarRowKey, siblingIndex: Int, nextIndex: Int, row: Int) -> SidebarGroupDragPlan.Block {
        let head = SidebarRow(key: key, y: 40, height: 90, section: band, group: nil, siblingIndex: siblingIndex, parentIndex: nil,
                              isLastInGroup: false, isCollapsed: false, childCount: 0, groupColor: nil)
        return SidebarGroupDragPlan.Block(range: 40...130, head: head, nextIndex: nextIndex, row: row)
    }

    @Test func beforeABandsBlockIsBeforeItsFirstItemAndAfterItIsAfterItsLast() throws {
        // The run that follows the band's second node: its row names the node it sits before.
        let run = Self.block(.block("sec_pinned|after:pg-a"), siblingIndex: 2, nextIndex: 3, row: 7)
        var asked: [Int] = []
        let items: (Int) -> [String] = { row in
            asked.append(row)
            return ["pin-3", "pin-4", "pin-5"]
        }
        let before = try #require(SidebarGroupDrag.side(beside: run, after: false, doc: Self.doc(), blockItems: items))
        #expect(before.key == "pin-3")
        #expect(before.index == 2)
        let after = try #require(SidebarGroupDrag.side(beside: run, after: true, doc: Self.doc(), blockItems: items))
        #expect(after.key == "pin-5")
        // The block is no node: a group dropped after it takes the same node index as one dropped before it.
        #expect(after.index == 2)
        #expect(asked == [7, 7], "the block's own row is asked, nothing else of the list")
    }

    @Test func aBlockThatDrawsNoItemTakesNoGroupBesideIt() {
        let block = Self.block(.block("sec_pinned"), siblingIndex: 0, nextIndex: 1, row: 0)
        #expect(SidebarGroupDrag.side(beside: block, after: false, doc: Self.doc(), blockItems: { _ in [] }) == nil)
        #expect(SidebarGroupDrag.side(beside: block, after: true, doc: Self.doc(), blockItems: { _ in [] }) == nil)
    }

    static func slot(_ key: String, _ kind: SidebarDragGeometry.Slot.Kind) -> SidebarDragGeometry.Slot {
        SidebarDragGeometry.Slot(key: key, item: kind == .section ? nil : key, section: "sec_later", frame: .zero, kind: kind)
    }

    /// A titled section's block draws the section's header above its items. The header's slot counted as the
    /// block's first item, so an empty titled section's block had a place above its title: a dragged group's card
    /// took it, the title moved down under the pointer and the section's empty zone opened and shut
    /// (`SidebarDragStartKeepsRowsTests.aGroupDropsIntoAnEmptySectionAboveIt`).
    @Test func anEmptyTitledSectionsBlockTakesNoGroupBesideIt() {
        // The header alone: no item, so no side. The section's empty zone takes the group, as before blocks took drops.
        let alone = SidebarGroupDrag.itemKeys(of: [Self.slot("sec_later", .section)])
        #expect(alone.isEmpty)
        let titled = Self.block(.block("sec_later"), siblingIndex: 0, nextIndex: 0, row: 4)
        #expect(SidebarGroupDrag.side(beside: titled, after: false, doc: Self.doc(), blockItems: { _ in alone }) == nil)
        #expect(SidebarGroupDrag.side(beside: titled, after: true, doc: Self.doc(), blockItems: { _ in alone }) == nil)
    }

    /// A titled section that has items still takes a group as its first item and after its last one: the header is
    /// left out, the items keep their order. (The place for "first" is the slot above the block, so the card stands
    /// above the title: the title and the items are one block row.)
    @Test func aTitledBlockWithItemsTakesAGroupBeforeItsFirstItemAndAfterItsLast() throws {
        let items = SidebarGroupDrag.itemKeys(of: [Self.slot("sec_later", .section), Self.slot("item-1", .row), Self.slot("item-2", .tile)])
        #expect(items == ["item-1", "item-2"])
        let titled = Self.block(.block("sec_later"), siblingIndex: 0, nextIndex: 0, row: 4)
        let before = try #require(SidebarGroupDrag.side(beside: titled, after: false, doc: Self.doc(), blockItems: { _ in items }))
        #expect(before.key == "item-1", "before the first item, not on the header")
        #expect(before.index == 0)
        let after = try #require(SidebarGroupDrag.side(beside: titled, after: true, doc: Self.doc(), blockItems: { _ in items }))
        #expect(after.key == "item-2")
        #expect(after.index == 0)
    }

    @Test func rowsAndHeadersKeepTheirSides() throws {
        // What `groupDrop` answered before it knew blocks: a group's or a row's own item, a section after its header.
        let group = Self.block(.group(GroupID("pg-a")), siblingIndex: 1, nextIndex: 4, row: 3)
        let none: (Int) -> [String] = { _ in [] }
        let before = try #require(SidebarGroupDrag.side(beside: group, after: false, doc: Self.doc(), blockItems: none))
        #expect(before.key == "g_pg-a")
        #expect(before.index == 1)
        let after = try #require(SidebarGroupDrag.side(beside: group, after: true, doc: Self.doc(), blockItems: none))
        #expect(after.index == 4, "past the group's subgroups")
        let header = Self.block(.section(Self.band), siblingIndex: 0, nextIndex: 0, row: 0)
        #expect(SidebarGroupDrag.side(beside: header, after: false, doc: Self.doc(), blockItems: none) == nil)
        let first = try #require(SidebarGroupDrag.side(beside: header, after: true, doc: Self.doc(), blockItems: none))
        #expect(first.key == "sec_pinned")
        #expect(first.index == 0)
        // Without a document the row's side has no slot; the model's reorder takes the index.
        let plain = try #require(SidebarGroupDrag.side(beside: group, after: true, doc: nil, blockItems: none))
        #expect(plain.key == nil)
        #expect(plain.index == 4)
    }
}
