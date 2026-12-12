import CoreGraphics
@testable import CmuxNextSidebar
import Foundation
import Testing

/// A row held in a pinned group, or over one, is drawn where it will rest, and the gap opens there. A pinned group is
/// a group of the Pinned section: a document section, no machine's. The drag's look (`SidebarListView.displayLayout`:
/// the splice, and `SidebarEdits.reorder` behind it) refused every group outside a machine, so the rows stayed where
/// they were: the gap stayed at the row's own place and the card covered the row under it, while the drop landed in
/// the group (driven in the app, 2026-12-08: the card 71 pt under the open gap, inside one pinned group).
@MainActor @Suite struct SidebarDragLookPinnedGroupTests {
    typealias Shapes = SidebarDragLookSpliceTests

    static let band = SectionID.custom(SidebarDocStore.pinnedSection)

    /// The Pinned section with two pinned groups, over a machine's list with loose rows and a group.
    static func sections() -> [SidebarSection] {
        let pinned = SidebarSection(kind: .custom(SidebarCustomSection(id: SidebarDocStore.pinnedSection)), nodes: [
            .group(Shapes.group("pa", [Shapes.ws("pa0"), Shapes.ws("pa1"), Shapes.ws("pa2")])),
            .group(Shapes.group("pb", [Shapes.ws("pb0"), Shapes.ws("pb1")])),
        ])
        let list = Shapes.machineSection([
            .workspace(Shapes.ws("l0")), .group(Shapes.group("ga", [Shapes.ws("ga0"), Shapes.ws("ga1")])), .workspace(Shapes.ws("l1")),
        ])
        return [pinned, list]
    }

    /// Each drag: the rows held, the pinned group they are held in, the slot among its rows (counted without them),
    /// and the rows that group lists then.
    static let drags: [(ids: [String], group: String, index: Int, lists: [String])] = [
        (["pa0"], "pa", 2, ["pa1", "pa2", "pa0"]), // to the end of its own pinned group
        (["pa2"], "pa", 0, ["pa2", "pa0", "pa1"]), // to its top
        (["pa0"], "pb", 1, ["pb0", "pa0", "pb1"]), // into the next pinned group
        (["l0"], "pa", 1, ["pa0", "l0", "pa1", "pa2"]), // an unpinned loose row into a pinned group
        (["ga0"], "pb", 2, ["pb0", "pb1", "ga0"]), // a row of an unpinned group to a pinned group's end
        (["pa0", "pa1"], "pa", 1, ["pa2", "pa0", "pa1"]), // two rows together
    ]

    /// The workspaces group `id` lists in `layout`, top to bottom.
    static func members(of id: String, in layout: SidebarLayout) -> [String] {
        layout.rows.compactMap { row -> String? in
            guard row.group == GroupID(id), case let .workspace(workspace) = row.key else { return nil }
            return workspace.rawValue
        }
    }

    /// The look the list draws for `ids` held at `position`: the splice, which lays it out (it does not fall back),
    /// and is what `make` lays out for the moved rows.
    static func look(_ ids: [String], to position: DropPosition) throws -> SidebarLayout {
        let sections = Self.sections()
        let moving = ids.map { WorkspaceID($0) }
        let options = Shapes.lookOptions(active: nil)
        var baseOptions = options
        baseOptions.excludedWorkspaces.formUnion(moving)
        let base = SidebarLayout.make(sections: sections, metrics: Shapes.metrics, options: baseOptions)
        let splice = SidebarDragLook(base: base, sections: sections, options: options, moving: moving)
        let spliced = try #require(splice.layout(to: position, metrics: Shapes.metrics), "\(ids) to \(position): the look fell back")
        let made = Shapes.made(sections, moving: moving, to: position, options: options)
        #expect(spliced == made, "\(ids) to \(position): the splice is not what make lays out")
        return made
    }

    @Test func aRowHeldInAPinnedGroupIsDrawnAtItsSlot() throws {
        for drag in Self.drags {
            let position = DropPosition(section: Self.band, group: GroupID(drag.group), index: drag.index)
            let layout = try Self.look(drag.ids, to: position)
            #expect(Self.members(of: drag.group, in: layout) == drag.lists, "\(drag.ids) to \(position)")
            let at = try #require(layout.position(of: .workspace(WorkspaceID(drag.ids[0]))), "\(drag.ids): not drawn")
            let held = layout.rows[at]
            #expect(held.section == Self.band, "\(drag.ids) to \(position): drawn outside the Pinned section")
            #expect(held.group == GroupID(drag.group), "\(drag.ids) to \(position): drawn outside the group")
            // The gap is the held rows' own place in the look: where the drop resolver maps the pointer from.
            #expect(layout.gapY == held.y, "\(drag.ids) to \(position): the gap is not at the slot")
        }
    }

    /// Every drag of this list to every slot: the splice is what `make` lays out, or it falls back (a top-level slot
    /// of the Pinned section does).
    @Test func everySlotBesideAPinnedGroupSplicesAsMakeLaysItOut() {
        let (spliced, _) = Shapes.check("pinned groups over a machine", Self.sections(), active: nil)
        #expect(spliced > 0, "pinned groups over a machine: no slot spliced")
    }

    /// Favorites lists no group: the look still takes no group slot there, and leaves the rows as they were.
    @Test func favoritesStillTakesNoGroupSlot() {
        var sections = [
            SidebarSection(kind: .pinned, nodes: [.workspace(Shapes.ws("f0"))]),
            Shapes.machineSection([.workspace(Shapes.ws("l0")), .group(Shapes.group("ga", [Shapes.ws("ga0"), Shapes.ws("ga1")]))]),
        ]
        let before = sections
        let slot = DropPosition(section: .pinned, group: GroupID("ga"), index: 0)
        #expect(!SidebarEdits.reorder([WorkspaceID("l0")], to: slot, in: &sections, prunes: false))
        #expect(sections == before)
    }
}
