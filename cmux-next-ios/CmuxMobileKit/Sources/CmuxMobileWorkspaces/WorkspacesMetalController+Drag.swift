#if os(iOS)
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import OSLog
import QuartzCore
import UIKit

private let dragLog = Logger(subsystem: "dev.cmux.mobile", category: "workspaces-metal-drag")

/// Drag to reorder in the Metal list: the same rules as the UICollectionView list's
/// (cmux-next-ios/docs/workspace-drag-reorder.md, `WorkspacesCollection+Drag.swift`), with the renderer's own drag:
/// a long press then a move lifts the row, the rows part around a gap that follows the finger, and the row settles
/// into its slot on the drop.
///
/// The places a row may land, and the gap's neighbours as the owner names them, are `WorkspaceDropGapNaming`'s (one
/// set of rules for both lists); the owner plans the drop on the Mac (`row_drop`) and answers; the list holds its
/// models from the lift until a model shows the drop (`WorkspacesRowDropHolding`). Out of the row's lane (another
/// Mac's rows, the other tier, another section) the gap stops at the lane's nearest end, so the gap always shows
/// where the row lands.
extension WorkspacesMetalController: @preconcurrency ListDragDelegate {
    func listCanDrag(_ row: ListRow) -> Bool {
        guard let lift = liftable(row) else {
            dragLog.debug("lift refused \(row.id, privacy: .public)")
            return false
        }
        let (item, section) = lift
        if renamingID != nil { endRenameField(commit: true) }
        closeSwipe(animated: false)
        var drag = RowDrag(id: row.id, item: item, section: section)
        drag.began = true
        rowDrag = drag
        rowDragBegan += 1
        dragLog.debug("lift \(row.id, privacy: .public) in \(section, privacy: .public)")
        return true
    }

    /// Whether the row would lift, nothing taken: the system drag asks as the finger rests, before the lift.
    func listMayDrag(_ row: ListRow) -> Bool { liftable(row) != nil }

    /// The row's item and section when it may lift: a workspace row, no drag under way, and the owner agrees.
    private func liftable(_ row: ListRow) -> (WorkspacesListItem, String)? {
        guard rowDrag.map({ $0.began || $0.dropped }) != true, let item = items[row.id], case .row = item,
              let section = shownSections.first(where: { $0.items.contains(row.id) })?.id,
              actions?.canDrag?(section, item) == true else { return nil }
        return (item, section)
    }

    func listValidateDrop(_ proposal: ListDropProposal, dragging: ListItem, over: ListItem) -> ListDropProposal? {
        guard var drag = rowDrag, let list = itemsWithout(drag) else { return nil }
        let accepted = Self.resolve(proposal, over: over, drag: drag, list: list, items: items,
                                    sections: shownSections.map(\.id))
        drag.gap = accepted?.gap
        drag.intoHeader = accepted?.into
        rowDrag = drag
        showJoined(accepted.flatMap { $0.into ?? WorkspaceDropGapNaming.joinedHeader($0.gap, sections: shownSections, items: items) })
        return accepted?.proposal
    }

    /// A group header's into band, the same as the UICollectionView list's (`WorkspaceDropGapNaming.intoBand`).
    func listIntoBand(for row: ListItem, holding: Bool) -> ClosedRange<CGFloat> {
        WorkspaceDropGapNaming.intoBand(holding: holding)
    }

    func listPerformDrop(_ row: ListRow, at target: ListDropTarget) {
        showJoined(nil)
        guard var drag = rowDrag, drag.id == row.id, let gap = drag.gap,
              let section = shownSections.firstIndex(where: { $0.id == drag.section }) else {
            finishDrag()
            return
        }
        drag.dropped = true
        rowDrag = drag
        var sections = shownSections
        var order = sections[section].items.filter { $0 != drag.id }
        var hidden = false
        if let into = drag.intoHeader, case let .group(header)? = items[into], let at = order.firstIndex(of: into) {
            if header.group.isCollapsed {
                // Into a folded group: the row folds away with it.
                hidden = true
            } else {
                // Into an open group: after its last row shown.
                var end = at + 1
                while end < order.count, case let .row(model)? = items[order[end]], model.workspace.group?.id == header.group.id { end += 1 }
                order.insert(drag.id, at: end)
            }
        } else if let at = Self.localIndex(of: target.insertionIndex, in: target.sectionID, drag: drag, list: order, engineItems: shownRowsWithoutDragged()) {
            order.insert(drag.id, at: at)
        } else {
            order = sections[section].items
        }
        sections[section].items = order
        let at = order.firstIndex(of: drag.id)
        let settle = DropSettle(id: drag.id, above: at.flatMap { $0 > 0 ? order[$0 - 1] : nil },
                                below: at.flatMap { $0 + 1 < order.count ? order[$0 + 1] : nil }, hidden: hidden,
                                deadline: CACurrentMediaTime() + WorkspacesListController.settleLimit)
        let moved = sections != shownSections
        if moved {
            // The row lands in the gap in this frame (the renderer settles it there from the finger).
            if hidden { items[drag.id] = nil }
            showDropped(sections)
        }
        guard moved, !gap.isOwnPlace(of: Self.workspaceID(drag)) else {
            dragLog.debug("drop not sent: moved=\(moved)")
            finishDrag()
            return
        }
        dropSettle = settle
        rowDropCount += 1
        dragLog.debug("drop \(drag.id, privacy: .public) inner=\(gap.inner) into=\(gap.into ?? "-", privacy: .public)")
        let id = drag.id
        let item = drag.item
        finishDrag()
        actions?.drop?(item, gap) { [weak self] accepted in self?.dropAnswered(id: id, accepted: accepted) }
    }

    func listDragCancelled(_ row: ListRow) {
        showJoined(nil)
        dragLog.debug("drag cancelled \(row.id, privacy: .public)")
        finishDrag()
    }

    /// The drag is over: what was held shows, unless a drop waits for a model that shows it (`dropSettle`).
    private func finishDrag() {
        rowDrag = nil
        // After the engine's own settle starts (it runs right after this delegate call).
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated { self?.releaseHeldModel() }
        }
    }

    /// Shows `sections` (the shown order with the dropped row moved) at once, with no model.
    func showDropped(_ sections: [ListSectionIDs]) {
        shownSections = sections
        forgetShownModel()
        show(animated: true)
    }

    // MARK: Where a proposal lands

    /// A proposal the list accepts: the proposal to show (redirected into the lane), the gap it names and the
    /// group header it goes into.
    struct Accepted: Equatable {
        var proposal: ListDropProposal
        var gap: WorkspaceDropGap
        var into: String?
    }

    /// The renderer's proposal over `over` as the list takes it. Into a header of the row's lane: into its group.
    /// Between rows: the gap at that slot of the dragged row's section, if the row may land there; out of its lane,
    /// the lane's nearest end. Nil: the section has no place for the row.
    static func resolve(_ proposal: ListDropProposal, over: ListItem, drag: RowDrag, list: [String],
                        items: WorkspacesListItems, sections: [String]) -> Accepted? {
        if proposal.region == .into, let header = WorkspaceDropGapNaming.intoGroup(over.row.id, of: drag, items: items) {
            return Accepted(proposal: proposal, gap: WorkspaceDropGap(into: header.group.id), into: over.row.id)
        }
        guard let lane = WorkspaceDropGapNaming.lane(of: drag, list: list, items: items) else { return nil }
        // The slot in the section without the row.
        let slot: Int
        if over.sectionID == drag.section, let at = list.firstIndex(of: over.row.id) {
            slot = proposal.region == .before ? at : at + 1
        } else {
            // Another section: its end that faces the row's section.
            let above = (sections.firstIndex(of: over.sectionID) ?? 0) < (sections.firstIndex(of: drag.section) ?? 0)
            slot = above ? lane.lowerBound : lane.upperBound
        }
        let clamped = min(max(slot, lane.lowerBound), lane.upperBound)
        // Redirected, the proposal names the lane's own row at that end (a row of another lane, or another section's,
        // would put the gap in its place: before a header is the section above).
        let shown: ListDropProposal
        if over.sectionID == drag.section, clamped == slot, proposal.region != .into {
            shown = proposal
        } else if clamped == lane.upperBound {
            shown = ListDropProposal(rowID: list[clamped - 1], region: .after)
        } else {
            shown = ListDropProposal(rowID: list[clamped], region: .before)
        }
        let gap = WorkspaceDropGapNaming.gap(for: drag, list: list, at: clamped, items: items) { aboveID, _ in
            // The finger's row's lower half under a group's last row: the gap's upper half (it joins the group).
            shown.rowID == aboveID && shown.region == .after
        }
        guard let gap else { return nil }
        return Accepted(proposal: shown, gap: gap, into: nil)
    }

    /// The section-local slot of an engine target (an index into every shown row without the dragged one).
    static func localIndex(of insertionIndex: Int, in sectionID: String, drag: RowDrag, list: [String], engineItems: [String]) -> Int? {
        guard sectionID == drag.section else { return nil }
        let before = engineItems.prefix(max(0, min(insertionIndex, engineItems.count)))
        let inSection = Set(list)
        return min(before.reduce(0) { $0 + (inSection.contains($1) ? 1 : 0) }, list.count)
    }

    /// Every row the renderer shows, in order, without the dragged one (what its target indexes).
    private func shownRowsWithoutDragged() -> [String] {
        guard let view = list else { return [] }
        let dragged = rowDrag?.id
        return view.engine.items.map(\.row.id).filter { $0 != dragged }
    }

    /// The section's items with the dragged row taken out (where the gap is counted).
    func itemsWithout(_ drag: RowDrag) -> [String]? {
        shownSections.first { $0.id == drag.section }.map { $0.items.filter { $0 != drag.id } }
    }

    private static func workspaceID(_ drag: RowDrag) -> String {
        if case let .row(model) = drag.item { return model.workspace.id }
        return ""
    }

    /// The group header the drop goes into, or whose group the gap joins, drawn highlighted.
    private func showJoined(_ header: String?) {
        let changed = presenter.emphasize(header.map { [$0] } ?? [])
        guard !changed.isEmpty, let list else { return }
        list.engine.invalidateRows(Array(changed))
        list.setNeedsRedraw()
    }
}
#endif

#if os(iOS)
extension WorkspacesMetalController: WorkspacesRowDropHolding {}
#endif
