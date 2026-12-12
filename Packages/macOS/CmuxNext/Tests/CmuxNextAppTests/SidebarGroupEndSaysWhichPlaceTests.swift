import AppKit
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// The list says which of the two places at a group's end a held card has. While its slot is in the group, the
/// group's header takes its drop fill when the carried rows would join the group, and the stretch of the group's rail
/// beside the slot takes the drop's tint; a slot after the group leaves both plain.
/// User, 2026-12-08: the boundary between the end of a group and the row after it is split so that "the upper part
/// assumes placement in the group while the bottom half assumes placement outside the group after it".
/// The list is `SidebarGroupEndOwnPlaceDragTests`': loose `w1`, group `g` (`m1`, `m2`, `m3`), loose `w2`, `w3`.
@MainActor @Suite(.serialized, .closesItsWindows,
                  .enabled(if: SidebarGroupEndHomeRule.isLinked, "the linked reducer library does not read a drag's own place: build it from this source"))
struct SidebarGroupEndSaysWhichPlaceTests {
    typealias Own = SidebarGroupEndOwnPlaceDragTests
    typealias Home = SidebarGroupEndHomeDragTests

    static let group = GroupID("g")

    /// Whether `g`'s header shows its drop fill.
    static func headerFilled(_ list: SidebarListView) throws -> Bool {
        try #require(list.rowViews[.group(group)] as? GroupHeaderRowView, "the group's header has no view").isDropTarget
    }

    /// The stretch of `g`'s line the list marks for the held drag (list coordinates).
    static func stretch(_ list: SidebarListView) -> ClosedRange<CGFloat>? {
        list.groupLineViews.lines.first { $0.group == group }?.drop
    }

    /// Where `g`'s rail ends (list coordinates): the bottom of the view that draws it, which clips the stretch's tint.
    static func railEnd(_ list: SidebarListView) throws -> CGFloat {
        let line = try #require(list.groupLineViews.lines.first { $0.group == group }, "the group has no line")
        return try #require(line.isBlock ? line.blockRailLine?.frame : line.frame, "the group has no rail").maxY
    }

    /// The row from under the group, carried up into it: the header fills, the rail runs down beside the slot and is
    /// marked from the slot's top to its bottom. Back at the point it was pressed at, after the group, both are plain
    /// and the rail ends at the last member. Seen 2026-12-09 in an app: the stretch was marked and the rail ended at
    /// the last member all the same, so its view cut the tint off and only the header said "in the group".
    @Test func aRowThatJoinsAtTheGroupsEndFillsItsHeaderAndMarksItsRail() throws {
        let drops = Own.Drops()
        let (list, window) = Own.list(drops)
        defer { window.close() }
        let (start, distance) = try Home.joins(list)
        let up = Own.down(-(distance + 4))
        try Own.press(list, "w2", then: up)
        #expect(list.drag?.docTarget == Home.joined, "at the turn: \(String(describing: list.drag?.docTarget))")
        let filledIn = try Self.headerFilled(list)
        #expect(filledIn, "last in the group: the header is plain")
        let slot = try #require(list.displayed.row(for: .workspace(WorkspaceID("w2"))))
        let marked = Self.stretch(list)
        #expect(marked == (slot.y...slot.maxY), "last in the group: the rail's stretch is \(String(describing: marked))")
        let endIn = try Self.railEnd(list)
        #expect(abs(endIn - slot.maxY) < 0.5, "last in the group: the rail ends at \(endIn), the slot at \(slot.maxY)")
        Own.move(list, from: start, to: Home.back(along: up))
        #expect(list.drag?.docTarget?.parent == nil, "back where it was pressed: \(String(describing: list.drag?.docTarget))")
        let filledAfter = try Self.headerFilled(list)
        #expect(!filledAfter, "after the group: the header is filled")
        let markedAfter = Self.stretch(list)
        #expect(markedAfter == nil, "after the group: the rail's stretch is \(String(describing: markedAfter))")
        let last = try #require(list.displayed.row(for: .workspace(WorkspaceID("m3"))))
        let endAfter = try Self.railEnd(list)
        #expect(abs(endAfter - last.maxY) < 0.5, "after the group: the rail ends at \(endAfter), the last member at \(last.maxY)")
    }

    /// A member moved up inside its own group joins nothing, so the header stays plain; its slot is in the group, so
    /// the rail beside it is marked.
    @Test func aMemberMovedInsideItsGroupLeavesTheHeaderPlainAndMarksTheRail() throws {
        let drops = Own.Drops()
        let (list, window) = Own.list(drops)
        defer { window.close() }
        let row = try #require(list.displayed.row(for: .workspace(WorkspaceID("m2"))))
        try Own.press(list, "m2", then: Own.down(-(row.height / 2 + list.displayed.rowSpacing + 2)))
        #expect(list.drag?.docTarget?.parent == "g", "above the member over it: \(String(describing: list.drag?.docTarget))")
        let filled = try Self.headerFilled(list)
        #expect(!filled, "a row of the group, inside it: the header is filled")
        let slot = try #require(list.displayed.row(for: .workspace(WorkspaceID("m2"))))
        let marked = Self.stretch(list)
        #expect(marked == (slot.y...slot.maxY), "inside the group: the rail's stretch is \(String(describing: marked))")
    }

    /// The group's last member, carried down until it is after the group: the header is plain and no stretch of the
    /// rail is marked.
    @Test func theLastMemberCarriedOutAfterTheGroupLeavesBothPlain() throws {
        let drops = Own.Drops()
        let (list, window) = Own.list(drops)
        defer { window.close() }
        let row = try #require(list.displayed.row(for: .workspace(WorkspaceID("m3"))))
        try Own.press(list, "m3", then: Own.down(row.height / 2 + list.displayed.rowSpacing + 4))
        #expect(list.drag?.docTarget?.parent == nil, "past the gap: \(String(describing: list.drag?.docTarget))")
        let filled = try Self.headerFilled(list)
        #expect(!filled, "after the group: the header is filled")
        let marked = Self.stretch(list)
        #expect(marked == nil, "after the group: the rail's stretch is \(String(describing: marked))")
    }
}
