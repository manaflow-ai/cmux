#if os(iOS)
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// The Metal list's drag (`WorkspacesMetalController+Drag.swift`): the renderer's proposal over a row becomes the
/// gap the owner sends (`WorkspaceDropGap`, the rules the UICollectionView list's `theGapFollowsTheFingerNotThePlaceholder`
/// and its siblings check); a place out of the dragged row's lane is refused, as in the UIKit list; with the finger,
/// the slot and a closing gap's split are the UIKit list's.
@MainActor
struct WorkspacesMetalDragTests {
    static func row(_ id: String, mac: String = "mac-1", group: MacWorkspaceGroup? = nil) -> WorkspacesListItem {
        var ws = Workspace(id: id, macID: mac, title: id, directory: "~/\(id)", branch: "main", tabs: [], lastActivityAt: Date())
        ws.group = group
        return .row(WorkspaceRowModel(workspace: ws, status: .idle, isStale: false, tracksMacData: false, canManage: true,
                                      canArrange: true, canDuplicate: true, canMoveUp: false, canMoveDown: false))
    }

    /// The renderer's items for `sections` (ids only: the drag reads ids and sections).
    static func listItems(_ sections: [(String, [String])]) -> [String: ListItem] {
        let snapshot = ListSnapshot(sections: sections.map { id, rows in
            ListSection(id: id, rows: rows.map { ListRow(id: $0, content: $0) })
        })
        return Dictionary(uniqueKeysWithValues: snapshot.flattened().map { ($0.row.id, $0) })
    }

    static func drag(_ id: String, items: WorkspacesListItems, section: String = "recent") -> RowDrag {
        var drag = RowDrag(id: id, item: items[id]!, section: section)
        drag.began = true
        return drag
    }

    @Test func aProposalBetweenRowsNamesItsNeighbours() throws {
        let items: WorkspacesListItems = ["ws.a": Self.row("a"), "ws.b": Self.row("b"), "ws.c": Self.row("c")]
        let order = ["ws.a", "ws.b", "ws.c"]
        let shown = Self.listItems([("recent", order)])
        let drag = Self.drag("ws.c", items: items)
        let list = order.filter { $0 != drag.id }
        // Over b's upper half: between a and b.
        let before = try #require(WorkspacesMetalController.resolve(ListDropProposal(rowID: "ws.b", region: .before), over: shown["ws.b"]!,
                                                                    drag: drag, list: list, items: items, sections: ["recent"]))
        #expect(before.gap.above == .workspace("a"))
        #expect(before.gap.below == .workspace("b"))
        #expect(before.into == nil)
        // Over a's upper half: the top.
        let top = try #require(WorkspacesMetalController.resolve(ListDropProposal(rowID: "ws.a", region: .before), over: shown["ws.a"]!,
                                                                 drag: drag, list: list, items: items, sections: ["recent"]))
        #expect(top.gap.above == nil)
        #expect(top.gap.below == .workspace("a"))
    }

    @Test func outOfTheLaneThePlaceIsRefused() throws {
        // Two Macs' rows in one section: mac-1's c over mac-2's y has no place (the UIKit list forbids it, no line).
        let items: WorkspacesListItems = ["ws.a": Self.row("a"), "ws.b": Self.row("b"), "ws.c": Self.row("c"),
                                                   "ws.x": Self.row("x", mac: "mac-2"), "ws.y": Self.row("y", mac: "mac-2")]
        let order = ["ws.c", "ws.a", "ws.b", "ws.x", "ws.y"]
        let shown = Self.listItems([("recent", order)])
        let drag = Self.drag("ws.c", items: items)
        let list = order.filter { $0 != drag.id }
        #expect(WorkspacesMetalController.resolve(ListDropProposal(rowID: "ws.y", region: .after), over: shown["ws.y"]!,
                                                  drag: drag, list: list, items: items, sections: ["recent"]) == nil)
        // Another section above (Pinned): the section's top, as the UIKit list counts the finger above it.
        let pinned = Self.listItems([("pinned", ["ws.p"]), ("recent", order)])
        let up = try #require(WorkspacesMetalController.resolve(ListDropProposal(rowID: "ws.p", region: .before), over: pinned["ws.p"]!,
                                                                drag: drag, list: list, items: items, sections: ["pinned", "recent"]))
        #expect(up.proposal == ListDropProposal(rowID: "ws.a", region: .before))
        #expect(up.gap.below == .workspace("a"))
    }

    @Test func underAGroupsLastRowTheUpperHalfJoinsIt() throws {
        let group = MacWorkspaceGroup(id: "g", name: "G")
        let header = WorkspaceGroupHeaderModel(group: group, macID: "mac-1", count: 1, canEdit: true)
        let items: WorkspacesListItems = ["group.g": .group(header), "ws.m": Self.row("m", group: group),
                                                   "ws.o": Self.row("o"), "ws.d": Self.row("d")]
        let order = ["group.g", "ws.m", "ws.o", "ws.d"]
        let shown = Self.listItems([("recent", order)])
        let drag = Self.drag("ws.d", items: items)
        let list = order.filter { $0 != drag.id }
        // The lower half of the group's last row: the gap joins the group.
        let joins = try #require(WorkspacesMetalController.resolve(ListDropProposal(rowID: "ws.m", region: .after), over: shown["ws.m"]!,
                                                                   drag: drag, list: list, items: items, sections: ["recent"]))
        #expect(joins.gap.inner)
        #expect(WorkspaceDropGapNaming.joinedHeader(joins.gap, sections: [ListSectionIDs(id: "recent", items: order)], items: items) == "group.g")
        // The upper half of the row under it: the same slot, out of the group.
        let leaves = try #require(WorkspacesMetalController.resolve(ListDropProposal(rowID: "ws.o", region: .before), over: shown["ws.o"]!,
                                                                    drag: drag, list: list, items: items, sections: ["recent"]))
        #expect(!leaves.gap.inner)
        #expect(leaves.gap.above == joins.gap.above && leaves.gap.below == joins.gap.below)
        // The header's middle: into the group.
        let into = try #require(WorkspacesMetalController.resolve(ListDropProposal(rowID: "group.g", region: .into), over: shown["group.g"]!,
                                                                  drag: drag, list: list, items: items, sections: ["recent"]))
        #expect(into.into == "group.g")
        #expect(into.gap.into == "g")
    }

    /// Rows of 40 pt from y 0, in order.
    static func frames(_ order: [String]) -> (String) -> CGRect? {
        { id in order.firstIndex(of: id).map { CGRect(x: 0, y: CGFloat($0) * 40, width: 300, height: 40) } }
    }

    @Test func theFingerCountsTheRowsWhoseMiddleIsAboveIt() {
        let frame = Self.frames(["ws.b", "ws.c", "ws.d"])
        #expect(WorkspacesMetalController.fingerSlot(10, list: ["ws.b", "ws.c", "ws.d"], frame: frame) == 0)
        #expect(WorkspacesMetalController.fingerSlot(21, list: ["ws.b", "ws.c", "ws.d"], frame: frame) == 1)
        #expect(WorkspacesMetalController.fingerSlot(59, list: ["ws.b", "ws.c", "ws.d"], frame: frame) == 1)
        #expect(WorkspacesMetalController.fingerSlot(500, list: ["ws.b", "ws.c", "ws.d"], frame: frame) == 3)
    }

    @Test func underAGroupTheFingerSplitsTheGapAsTheUIKitListDoes() throws {
        let group = MacWorkspaceGroup(id: "g", name: "G")
        let header = WorkspaceGroupHeaderModel(group: group, macID: "mac-1", count: 1, canEdit: true)
        let items: WorkspacesListItems = ["group.g": .group(header), "ws.m": Self.row("m", group: group),
                                          "ws.o": Self.row("o"), "ws.d": Self.row("d")]
        let order = ["group.g", "ws.m", "ws.o", "ws.d"]
        let shown = Self.listItems([("recent", order)])
        let drag = Self.drag("ws.d", items: items)
        let list = order.filter { $0 != drag.id }
        // Cells: g 0...40, m 40...80, o 80...120 (d's own slot after them). The gap after m runs from m's middle (60)
        // to o's (100): its upper half (to 80) joins the group, whatever the engine's region says.
        let frame = Self.frames(order)
        func at(_ y: CGFloat) throws -> WorkspacesMetalController.Accepted {
            try #require(WorkspacesMetalController.resolve(ListDropProposal(rowID: "ws.o", region: .before), over: shown["ws.o"]!,
                                                           drag: drag, list: list, items: items, sections: ["recent"],
                                                           finger: y, frame: frame))
        }
        let joins = try at(75)
        #expect(joins.slot == 2 && joins.gap.inner && joins.closes == "g")
        let leaves = try at(85)
        #expect(leaves.slot == 2 && !leaves.gap.inner)
        #expect(WorkspacesMetalController.moves(joins, own: 3, group: nil))
        #expect(WorkspacesMetalController.moves(leaves, own: 3, group: nil))
    }

    @Test func atItsOwnPlaceADropMovesOnlyIntoOrOutOfTheGroupAbove() throws {
        let group = MacWorkspaceGroup(id: "g", name: "G")
        let header = WorkspaceGroupHeaderModel(group: group, macID: "mac-1", count: 1, canEdit: true)
        let items: WorkspacesListItems = ["group.g": .group(header), "ws.m": Self.row("m", group: group),
                                          "ws.o": Self.row("o"), "ws.d": Self.row("d")]
        let order = ["group.g", "ws.m", "ws.o", "ws.d"]
        let shown = Self.listItems([("recent", order)])
        // o (no group) at its own slot (2) under the group's last row.
        let drag = Self.drag("ws.o", items: items)
        let list = order.filter { $0 != drag.id }
        let frame = Self.frames(order)
        func at(_ y: CGFloat) throws -> WorkspacesMetalController.Accepted {
            try #require(WorkspacesMetalController.resolve(ListDropProposal(rowID: "ws.d", region: .before), over: shown["ws.d"]!,
                                                           drag: drag, list: list, items: items, sections: ["recent"],
                                                           finger: y, frame: frame))
        }
        // The gap after m runs from m's middle (60) to d's (140): the split is at 100.
        let stays = try at(110)
        #expect(stays.slot == 2 && !stays.gap.inner)
        #expect(!WorkspacesMetalController.moves(stays, own: 2, group: nil), "its own place, its own group: no line, no drop")
        let joins = try at(90)
        #expect(joins.slot == 2 && joins.gap.inner)
        #expect(WorkspacesMetalController.moves(joins, own: 2, group: nil), "its own place, into the group above")
    }

    @Test func theLineIsTheUIKitListsLine() {
        let color = ListColor(r: 0, g: 0.5, b: 1)
        let line = WorkspacesMetalController.dropLine(y: 100, inner: false, width: 402, color: color)
        #expect(line.frame == CGRect(x: 20, y: 98.5, width: 362, height: 3))
        #expect(line.radius == 1.5)
        let inner = WorkspacesMetalController.dropLine(y: 100, inner: true, width: 402, color: color)
        #expect(inner.frame == CGRect(x: 44, y: 98.5, width: 338, height: 3))
    }
}
#endif
