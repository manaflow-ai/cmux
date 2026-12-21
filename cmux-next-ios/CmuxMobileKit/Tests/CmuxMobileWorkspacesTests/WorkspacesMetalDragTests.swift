#if os(iOS)
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// The Metal list's drag (`WorkspacesMetalController+Drag.swift`): the renderer's proposal over a row becomes the
/// gap the owner sends (`WorkspaceDropGap`, the rules the UICollectionView list's `theGapFollowsTheFingerNotThePlaceholder`
/// and its siblings check), and a proposal out of the dragged row's lane stops at the lane's end.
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

    static func drag(_ id: String, items: [String: WorkspacesListItem], section: String = "recent") -> RowDrag {
        var drag = RowDrag(id: id, item: items[id]!, section: section)
        drag.began = true
        return drag
    }

    @Test func aProposalBetweenRowsNamesItsNeighbours() throws {
        let items: [String: WorkspacesListItem] = ["ws.a": Self.row("a"), "ws.b": Self.row("b"), "ws.c": Self.row("c")]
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

    @Test func outOfTheLaneTheGapStopsAtItsEnd() throws {
        // Two Macs' rows in one section: mac-1's c dragged over mac-2's x stops after b, mac-1's last row.
        let items: [String: WorkspacesListItem] = ["ws.a": Self.row("a"), "ws.b": Self.row("b"), "ws.c": Self.row("c"),
                                                   "ws.x": Self.row("x", mac: "mac-2"), "ws.y": Self.row("y", mac: "mac-2")]
        let order = ["ws.c", "ws.a", "ws.b", "ws.x", "ws.y"]
        let shown = Self.listItems([("recent", order)])
        let drag = Self.drag("ws.c", items: items)
        let list = order.filter { $0 != drag.id }
        let accepted = try #require(WorkspacesMetalController.resolve(ListDropProposal(rowID: "ws.y", region: .after), over: shown["ws.y"]!,
                                                                      drag: drag, list: list, items: items, sections: ["recent"]))
        #expect(accepted.proposal == ListDropProposal(rowID: "ws.b", region: .after))
        #expect(accepted.gap.above == .workspace("b"))
        #expect(accepted.gap.below == nil)
        // Another section above (Pinned): the lane's top.
        let pinned = Self.listItems([("pinned", ["ws.p"]), ("recent", order)])
        let up = try #require(WorkspacesMetalController.resolve(ListDropProposal(rowID: "ws.p", region: .before), over: pinned["ws.p"]!,
                                                                drag: drag, list: list, items: items, sections: ["pinned", "recent"]))
        #expect(up.proposal == ListDropProposal(rowID: "ws.a", region: .before))
        #expect(up.gap.below == .workspace("a"))
    }

    @Test func underAGroupsLastRowTheUpperHalfJoinsIt() throws {
        let group = MacWorkspaceGroup(id: "g", name: "G")
        let header = WorkspaceGroupHeaderModel(group: group, macID: "mac-1", count: 1, canEdit: true)
        let items: [String: WorkspacesListItem] = ["group.g": .group(header), "ws.m": Self.row("m", group: group),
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

    @Test func theEnginesSlotIsCountedInTheRowsSection() {
        let items: [String: WorkspacesListItem] = ["ws.a": Self.row("a"), "ws.b": Self.row("b"), "ws.c": Self.row("c")]
        let drag = Self.drag("ws.a", items: items)
        let list = ["ws.b", "ws.c"]
        // Every shown row without a: Pinned's title and p, then the list's title, b and c. Slot 4: after b.
        let engine = ["title.pinned", "ws.p", "title.recent", "ws.b", "ws.c"]
        #expect(WorkspacesMetalController.localIndex(of: 4, in: "recent", drag: drag, list: list, engineItems: engine) == 1)
        #expect(WorkspacesMetalController.localIndex(of: 2, in: "pinned", drag: drag, list: list, engineItems: engine) == nil)
    }
}
#endif
