import CoreGraphics
@testable import CmuxNextSidebar
import Testing

/// A pinned workspace held in a pinned group. The reducer's acceptance table takes it there (it stays pinned inside the
/// group; `cmux-layout-reducer`, `sidebar_doc/accept.rs`, with the rule's own tests in `drop_table_tests.rs`), so the
/// drag's geometry names a place among the group's members. A group lists its pinned members first, so the document
/// rests the row with them, and the list opens its gap there (`DropPosition.resting`), not between two members with no
/// pin under the pointer. A pinned workspace is one of the band's items: a block row draws it and it has no list row,
/// so the list moves no row for it and opens the gap instead (`SidebarLayoutOptions.gap`, which
/// `SidebarListView.displayLayout` sets for a held band item). The look an unpinned row has in a pinned group is
/// `SidebarDragLookPinnedGroupTests`.
@MainActor @Suite struct SidebarPinnedRowHeldInPinnedGroupTests {
    typealias Band = SidebarBandOrderLayoutTests
    typealias Shapes = SidebarDragLookSpliceTests

    static let doc = SidebarDocDrag(item: { key in
        switch key {
        case let .workspace(id): "w_\(id.rawValue)"
        case let .group(id): "g_\(id.rawValue)"
        default: nil
        }
    }, section: { $0 == Band.band ? Band.pinned : "sec_machine" }, begin: { _ in [:] }, drop: { _, _ in })

    /// The pinned groups: open with three members, the first of them pinned in it; folded; open with none.
    static func groups() -> [SidebarGroup] {
        var open = Band.group("pg-a", members: 3)
        open.workspaces[0].isPinnedInGroup = true
        return [open, Shapes.group("pg-f", [Shapes.ws("pf0"), Shapes.ws("pf1")], collapsed: true), Band.group("pg-e", members: 0)]
    }

    /// The list with Pinned in the document's order (p0, pg-a, p1, pg-f, pg-e, p2: `p0` to `p2` are the band's pinned
    /// workspaces, drawn in block rows) over a machine's three loose rows. `gap`: the slot a held band item opens.
    static func layout(gap: DropPosition? = nil, height: CGFloat = 28) -> SidebarLayout {
        let cut = SidebarBandRuns.cut([Band.layoutSection(["p0", "p1", "p2"])], orders: [Band.pinned: ["p0", "pg-a", "p1", "pg-f", "pg-e", "p2"]],
                                      groups: [Band.pinned: ["pg-a", "pg-f", "pg-e"]])
        var options = Band.options(cut)
        if let gap {
            options.gap = gap
            options.gapHeight = height
        }
        return SidebarLayout.make(sections: Band.sections(groups: groups()), metrics: .standard, options: options)
    }

    /// What the reducer answers for a pinned workspace of the band: a pinned group takes it onto its header and at
    /// every gap between its members; the gap after a last member that is not pinned is the band's own, after the
    /// group; no row of the list takes it.
    static func table() -> [String: SidebarDocAcceptance] {
        var table: [String: SidebarDocAcceptance] = [:]
        for group in ["pg-a", "pg-f", "pg-e"] { table["g_\(group)"] = SidebarDocAcceptance(before: true, into: true, after: true) }
        for member in 0..<3 { table["w_pg-a-w\(member)"] = SidebarDocAcceptance(before: true, into: false, after: member < 2) }
        for loose in 0..<3 { table["w_loose-\(loose)"] = SidebarDocAcceptance(before: false, into: false, after: false, refusal: "pinned") }
        return table
    }

    /// The rule itself: rows that keep a pin rest no lower than the end of the group's pinned members, rows with none
    /// no higher, and a place outside a group is its own.
    @Test func aDropRestsOnItsSideOfAGroupsPinnedMembers() {
        for index in 0...4 {
            let among = DropPosition(section: Band.band, group: GroupID("pg-a"), index: index)
            #expect(among.resting(pinnedRun: 2, keepsPin: true).index == min(index, 2), "a pinned row at \(index)")
            #expect(among.resting(pinnedRun: 2, keepsPin: false).index == max(index, 2), "a row with no pin at \(index)")
            #expect(among.resting(pinnedRun: 0, keepsPin: false) == among, "a group with no pinned member moved a row's place")
            #expect(among.resting(pinnedRun: 0, keepsPin: true).index == 0, "a pinned row is not the group's first pinned member")
            let top = DropPosition(section: Band.band, index: index)
            #expect(top.resting(pinnedRun: 2, keepsPin: true) == top && top.resting(pinnedRun: 2, keepsPin: false) == top,
                    "a place outside a group moved")
        }
    }

    @Test func heldAmongAPinnedGroupsMembersTheGapOpensWhereTheRowRests() throws {
        let plain = Self.layout()
        let geometry = Self.doc.geometry(plain, width: 240, acceptance: Self.table())
        let members = try (0..<3).map { try #require(plain.row(for: .workspace(WorkspaceID("pg-a-w\($0)"))), "member \($0): no row") }
        // Where the pointer holds the card: the member under it, its upper or lower half, the slot among the members.
        let places: [(member: Int, lower: Bool, slot: Int)] = [(0, false, 0), (0, true, 1), (1, false, 1), (1, true, 2), (2, false, 2)]
        for place in places {
            let under = members[place.member]
            let hit = try #require(geometry.hit(CGPoint(x: 100, y: place.lower ? under.maxY - 2 : under.y + 2)), "\(place): no hit")
            let item = "w_pg-a-w\(place.member)"
            // The drop names the place under the pointer: the document rests the row from there.
            let wanted = place.lower ? SidebarDocTarget(section: Band.pinned, parent: "g_pg-a", after: item)
                : SidebarDocTarget(section: Band.pinned, parent: "g_pg-a", before: item)
            #expect(hit.target == wanted, "\(place): the drop is not among the group's members")
            let pointed = DropPosition(section: Band.band, group: GroupID("pg-a"), index: place.slot)
            #expect(geometry.row(for: hit.slot).map { SidebarDocDrag.display(hit, row: $0) } == .position(pointed), "\(place): the hit's look is not that slot")
            // The gap: with the group's one pinned member, so never under a member with no pin.
            let rested = pointed.resting(pinnedRun: 1, keepsPin: true)
            #expect(rested.index == min(place.slot, 1), "\(place): the gap is not with the pinned member")
            // The list's look for a held band item: every row keeps its order, the gap opens at the slot and the rows
            // from the slot down step by the gap.
            let held = Self.layout(gap: rested)
            #expect(held.rows.map(\.key) == plain.rows.map(\.key), "\(place): a row moved")
            let slotY = members[rested.index].y
            let gapY = try #require(held.gapY, "\(place): no gap opened")
            #expect(abs(gapY - slotY) < 0.01, "\(place): the gap is not at the slot")
            #expect(abs(held.gapShift - (28 + held.rowSpacing)) < 0.01, "\(place): the gap is not the card's height")
            for before in plain.rows {
                let after = try #require(held.row(for: before.key), "\(place): \(before.key) is gone")
                let shift = before.y >= slotY - 0.01 ? held.gapShift : 0
                #expect(abs(after.y - (before.y + shift)) < 0.01, "\(place): \(before.key) is not around the gap")
            }
        }
    }

    /// Under the group's last member, which is not pinned, the gap is the band's own, after the group: the end of the
    /// pinned rows stays in reach when a group ends them.
    @Test func underAPinnedGroupsLastMemberTheGapIsTheBandsAfterTheGroup() throws {
        let plain = Self.layout()
        let geometry = Self.doc.geometry(plain, width: 240, acceptance: Self.table())
        let last = try #require(plain.row(for: .workspace(WorkspaceID("pg-a-w2"))))
        let hit = try #require(geometry.hit(CGPoint(x: 100, y: last.maxY - 2)))
        #expect(hit.target == SidebarDocTarget(section: Band.pinned, after: "g_pg-a"))
        guard case let .position(position)? = geometry.row(for: hit.slot).map({ SidebarDocDrag.display(hit, row: $0) }) else {
            Issue.record("the look is no gap")
            return
        }
        #expect(position.section == Band.band && position.group == nil, "the gap is inside a group: \(position)")
    }

    /// Onto a pinned group's header the group takes it and its header fills: open with members, folded, empty.
    @Test func heldOnAPinnedGroupsHeaderTheGroupTakesIt() throws {
        let plain = Self.layout()
        let geometry = Self.doc.geometry(plain, width: 240, acceptance: Self.table())
        for id in ["pg-a", "pg-f", "pg-e"] {
            let header = try #require(plain.row(for: .group(GroupID(id))), "\(id): no header")
            let hit = try #require(geometry.hit(CGPoint(x: 100, y: header.y + header.height / 2)), "\(id): no hit")
            #expect(hit.target == SidebarDocTarget(section: Band.pinned, parent: "g_\(id)"), "\(id): the drop is not into the group")
            #expect(geometry.row(for: hit.slot).map { SidebarDocDrag.display(hit, row: $0) } == .intoGroup(GroupID(id)), "\(id): the header does not fill")
        }
    }
}
