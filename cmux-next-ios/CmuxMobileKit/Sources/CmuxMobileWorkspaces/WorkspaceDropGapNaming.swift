#if os(iOS)
import CmuxMobileModel
import CoreGraphics
import Foundation

/// The list's half of a drop (cmux-next-ios/docs/workspace-drag-reorder.md): which places a dragged row may land
/// at, and the gap's neighbours as the owner names them (`WorkspaceDropGap`). The Mac's reducer plans the drop from
/// that (`row_drop`); this only says what the list showed. One set of rules for both lists: the UICollectionView's
/// drag (`WorkspacesCollection+Drag.swift`) and the Metal list's (`WorkspacesMetalController+Drag.swift`); each
/// gives its own geometry for the half of a gap the finger is in (`inner`).
enum WorkspaceDropGapNaming {
    /// The part of a group header (as a fraction of its height) where a drop goes into the group: the Mac's band,
    /// 25% to 75%; once in (`holding`), it holds to 10% and 90% so the gap opening under the header does not flip
    /// the target back and forth at its edge. Both lists use it.
    static func intoBand(holding: Bool) -> ClosedRange<CGFloat> {
        holding ? 0.1...0.9 : 0.25...0.75
    }

    /// Whether `id` (an item of `section`) is a place the dragged row may land next to: a row of its Mac in its tier
    /// (Pinned or the list), or, in the list, a group header of its Mac.
    static func inLane(_ id: String, of drag: RowDrag, section: String, items: [String: WorkspacesListItem]) -> Bool {
        guard section == drag.section, id != drag.id, case let .row(dragged) = drag.item, let item = items[id] else { return false }
        let ws = dragged.workspace
        switch item {
        case let .row(model):
            return model.workspace.macID == ws.macID && model.workspace.isPinned == ws.isPinned
        case let .group(header):
            return !ws.isPinned && header.macID == ws.macID
        default:
            return false
        }
    }

    /// The neighbour of the gap an item is, as the owner names it.
    static func neighbor(_ id: String, items: [String: WorkspacesListItem]) -> WorkspaceDropGap.Neighbor? {
        switch items[id] {
        case let .row(model)?: .workspace(model.workspace.id)
        case let .group(header)?: .group(header.group.id, open: !header.group.isCollapsed)
        default: nil
        }
    }

    /// The indices of `list` (the dragged row's section without it) the row may land between: the gap before
    /// `first` up to the gap after `last`. Nil: no place in this section.
    static func lane(of drag: RowDrag, list: [String], items: [String: WorkspacesListItem]) -> ClosedRange<Int>? {
        let lane = list.indices.filter { inLane(list[$0], of: drag, section: drag.section, items: items) }
        guard let first = lane.first, let last = lane.last else { return nil }
        return first...(last + 1)
    }

    /// The gap before item `at` of `list` (the section as it will be: without the dragged row), if the row may
    /// land there. `inner(aboveID, belowID)`: for a gap that closes a group (under its last member, over a row
    /// outside it), whether the finger is in its upper half, which joins the group (the Mac's card edge).
    static func gap(for drag: RowDrag, list: [String], at index: Int, items: [String: WorkspacesListItem],
                    inner: (_ above: String, _ below: String?) -> Bool) -> WorkspaceDropGap? {
        let at = min(max(index, 0), list.count)
        guard let lane = lane(of: drag, list: list, items: items), lane.contains(at) else { return nil }
        let aboveID = at > 0 && inLane(list[at - 1], of: drag, section: drag.section, items: items) ? list[at - 1] : nil
        let belowID = at < list.count && inLane(list[at], of: drag, section: drag.section, items: items) ? list[at] : nil
        // Rows of another lane on both sides: no place of this row's.
        guard aboveID != nil || belowID != nil else { return nil }
        var gap = WorkspaceDropGap(above: aboveID.flatMap { neighbor($0, items: items) },
                                   below: belowID.flatMap { neighbor($0, items: items) })
        if let aboveID, case let .row(above)? = items[aboveID], let group = above.workspace.group {
            let belowGroup: String? = belowID.flatMap { id in
                if case let .row(model)? = items[id] { return model.workspace.group?.id }
                return nil
            }
            if belowID == nil || belowGroup != group.id { gap.inner = inner(aboveID, belowID) }
        }
        return gap
    }

    /// The group header a drop "into" names, when `id` is a header of the dragged row's lane.
    static func intoGroup(_ id: String, of drag: RowDrag, items: [String: WorkspacesListItem]) -> WorkspaceGroupHeaderModel? {
        guard inLane(id, of: drag, section: drag.section, items: items), case let .group(header)? = items[id] else { return nil }
        return header
    }

    /// The header of the group a gap's upper half joins (`gap.inner`), for its highlight.
    static func joinedHeader(_ gap: WorkspaceDropGap, sections: [ListSectionIDs], items: [String: WorkspacesListItem]) -> String? {
        guard gap.inner, case let .workspace(above)? = gap.above, case let .row(model)? = items[WorkspacesListModel.rowID(above)],
              let group = model.workspace.group else { return nil }
        return sections.lazy.flatMap(\.items).first { id in
            if case let .group(header)? = items[id] { return header.group.id == group.id && header.macID == model.workspace.macID }
            return false
        }
    }
}
#endif
