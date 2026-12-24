#if os(iOS)
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import OSLog
import QuartzCore
import UIKit

private let dragLog = Logger(subsystem: "dev.cmux.mobile", category: "workspaces-metal-drag")

/// Drag to reorder in the Metal list, as the UICollectionView list drags
/// (cmux-next-ios/docs/workspace-drag-reorder.md, `WorkspacesCollection+Drag.swift`): a long press then a move lifts
/// the row, the other rows hold still and its own slot stays empty (`ListLayoutEngine.dragKeepsSlots`), a line shows
/// where it lands, and on the drop the order changes at once while the row flies from the finger into its slot.
///
/// The place is the finger's among the still rows, counted as the UIKit list counts it (the rows whose middle is above
/// the finger), with the same split for a gap that closes a group; the places a row may land and the gap's neighbours
/// are `WorkspaceDropGapNaming`'s (one set of rules for both lists). Out of the row's lane (another Mac's rows, the
/// other tier) the place is refused and no line shows, as in the UIKit list. The owner plans the drop on the Mac
/// (`row_drop`) and answers; the list holds its models from the lift until a model shows the drop
/// (`WorkspacesRowDropHolding`).
extension WorkspacesMetalController: @preconcurrency ListDragDelegate {
    func listCanDrag(_ row: ListRow) -> Bool {
        guard let lift = liftable(row) else {
            dragLog.debug("lift refused \(row.id, privacy: .public)")
            return false
        }
        let (item, section) = lift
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
        guard var drag = rowDrag, let rows = itemsWithout(drag) else {
            clearDropLine()
            return nil
        }
        let finger = list?.engine.dragPointer?.y
        var accepted = holdSpan("resolve") {
            Self.resolve(proposal, over: over, drag: drag, list: rows, items: items,
                         sections: shownSections.map(\.id), finger: finger) { [weak self] id in self?.cellFrame(of: id) }
        }
        // A place the Mac does not take (over a pinned group's header, Pinned's top level): no line, no highlight, and
        // letting go there puts the row back, as the UIKit list does (#87103 at c1275f71) and as on the Mac.
        if let gap = accepted?.gap, refuses(gap, &drag) { accepted = nil }
        drag.gap = accepted?.gap
        drag.intoHeader = accepted?.into
        drag.destination = accepted?.slot.flatMap { slot in
            shownSections.firstIndex { $0.id == drag.section }.map { IndexPath(item: slot, section: $0) }
        }
        drag.moves = accepted.map { Self.moves($0, own: ownIndex(of: drag), group: Self.draggedGroup(drag)) } ?? false
        rowDrag = drag
        // The header a drop goes into, or whose group a moving drop joins, highlighted; a line where a moving drop lands.
        let joins = accepted.flatMap { accepted in
            accepted.into ?? (drag.moves ? WorkspaceDropGapNaming.joinedHeader(accepted.gap, sections: shownSections, items: items) : nil)
        }
        holdSpan("showJoined") { showJoined(joins) }
        if let accepted, accepted.into == nil, drag.moves, let slot = accepted.slot {
            holdSpan("showDropLine") {
                showDropLine(rows: rows, at: slot, inner: accepted.gap.inner, own: ownIndex(of: drag) == slot ? drag.id : nil)
            }
        } else {
            clearDropLine()
        }
        return accepted?.proposal
    }

    /// Whether the Mac's rules refuse the row dropped at `gap` (`WorkspacesCollectionActions.refusesDrop`), asked once
    /// per gap as the UIKit list asks.
    private func refuses(_ gap: WorkspaceDropGap, _ drag: inout RowDrag) -> Bool {
        if drag.checked != gap {
            drag.checked = gap
            drag.refused = holdSpan("refusesDrop") { actions?.refusesDrop?(drag.item, gap) == true }
            if drag.refused { dragLog.debug("gap refused by the Mac's rules: \(String(describing: gap), privacy: .public)") }
        }
        return drag.refused
    }

    /// A group header's into band, the same as the UICollectionView list's (`WorkspaceDropGapNaming.intoBand`).
    func listIntoBand(for row: ListItem, holding: Bool) -> ClosedRange<CGFloat> {
        WorkspaceDropGapNaming.intoBand(holding: holding)
    }

    /// How long after a drop its action is sent: the settle spring's response (`ListMotion.settle`, 0.42 s), so the
    /// data path's work runs after the row has landed.
    static let dropSendDelay: TimeInterval = 0.45

    func listPerformDrop(_ row: ListRow, at target: ListDropTarget) {
        showJoined(nil)
        clearDropLine()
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
        } else if let destination = drag.destination {
            order.insert(drag.id, at: min(max(destination.item, 0), order.count))
        } else {
            order = sections[section].items
        }
        sections[section].items = order
        let at = order.firstIndex(of: drag.id)
        let settle = DropSettle(id: drag.id, above: at.flatMap { $0 > 0 ? order[$0 - 1] : nil },
                                below: at.flatMap { $0 + 1 < order.count ? order[$0 + 1] : nil }, hidden: hidden,
                                deadline: CACurrentMediaTime() + WorkspacesListController.settleLimit)
        let reordered = sections != shownSections
        // At its own place a drop can still move the row into or out of the group above it.
        let moved = reordered || (drag.intoHeader == nil && drag.moves)
        if reordered {
            // The row lands in its slot in this frame (the renderer flies it there from the finger).
            if hidden {
                items[drag.id] = nil
                // Into a folded group the row shrinks into the header's middle third and goes, as the UIKit list's
                // preview does (`coordinator.drop(_:intoItemAt:rect:)` with the cell's bounds inset by a third of its
                // width and 4 pt); it was gone in the drop's frame.
                if let into = drag.intoHeader, let list {
                    list.engine.landDroppedRow(into: into, insetX: Double(list.bounds.width) / 3, insetY: 4)
                }
            }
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
        // Sent once the row has settled: the list already shows the new order, and `dropSettle` holds the models that
        // come before the answer. Sent in the drop's turn, the data path's work (the drop, the store's write and the
        // screens it updates) ran under the settle and froze it, where the UIKit list's drop animation runs in the
        // render server (the parity clips at f12c7d8f: out-of-group 165 ms and into-group 95 ms without a frame mid-
        // settle, the UIKit list 102 and 0).
        // The action is taken now: a list closed before the send still sends its drop (only the answer needs the list).
        let drop = actions?.drop
        let send: () -> Void = { [weak self] in
            drop?(item, gap) { [weak self] accepted in self?.dropAnswered(id: id, accepted: accepted) }
        }
        if UIAccessibility.isReduceMotionEnabled {
            send()
        } else {
            // A run loop timer in the common modes: it fires while the list scrolls, and in a run loop spun from a
            // main queue block (a test's turn), where a main queue block queued after the drop would not run.
            let box = DropSend(send)
            RunLoop.main.add(Timer(timeInterval: Self.dropSendDelay, repeats: false) { _ in
                MainActor.assumeIsolated { box.send() }
            }, forMode: .common)
        }
    }

    /// The finger left the list (over the composer or a bar): no line, no highlight, no place, as the UIKit list's
    /// `dropSessionDidExit` clears them; letting go there puts the row back.
    func listDragExited(_ row: ListRow) {
        showJoined(nil)
        clearDropLine()
        guard var drag = rowDrag else { return }
        drag.gap = nil
        drag.intoHeader = nil
        drag.destination = nil
        drag.moves = false
        rowDrag = drag
    }

    func listDragCancelled(_ row: ListRow) {
        showJoined(nil)
        clearDropLine()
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

    /// Shows `sections` (the shown order with the dropped row moved) at once, with no model, unanimated as the UIKit
    /// list applies it; the engine flies the dropped row from the finger (unless motion is reduced).
    func showDropped(_ sections: [ListSectionIDs]) {
        shownSections = sections
        rules.deferredSections = nil
        forgetShownModel()
        show(animated: false)
    }

    // MARK: Where a proposal lands

    /// A proposal the list accepts: the proposal to show, the gap it names, the group header it goes into, the slot
    /// (in the section without the row) and, for a gap that closes a group, that group (nil: none, or no group).
    struct Accepted: Equatable {
        var proposal: ListDropProposal
        var gap: WorkspaceDropGap
        var into: String?
        var slot: Int?
        var closes: String?
    }

    /// The renderer's proposal over `over` as the list takes it. Into a header of the row's lane: into its group.
    /// Otherwise the slot of the row's section: with `finger` (viewport y) and `frame` (a row's cell in viewport
    /// coordinates), the rows whose middle is above the finger, and a gap that closes a group joins it above the
    /// middle of the stretch from the group's last row's middle to the next row's (a header's into band), as the
    /// UIKit list counts; without them, the proposal's slot. Another section's rows: the section's end on that side.
    /// Nil: the slot is out of the row's lane, or the section has no place for it.
    static func resolve(_ proposal: ListDropProposal, over: ListItem, drag: RowDrag, list: [String],
                        items: WorkspacesListItems, sections: [String], finger: CGFloat? = nil,
                        frame: ((String) -> CGRect?)? = nil) -> Accepted? {
        if proposal.region == .into, let header = WorkspaceDropGapNaming.intoGroup(over.row.id, of: drag, items: items) {
            return Accepted(proposal: proposal, gap: WorkspaceDropGap(into: header.group.id), into: over.row.id)
        }
        let slot: Int
        if let finger, let frame {
            slot = fingerSlot(finger, list: list, frame: frame)
        } else if over.sectionID == drag.section, let at = list.firstIndex(of: over.row.id) {
            slot = proposal.region == .before ? at : at + 1
        } else {
            let above = (sections.firstIndex(of: over.sectionID) ?? 0) < (sections.firstIndex(of: drag.section) ?? 0)
            slot = above ? 0 : list.count
        }
        var closes: String?
        let gap = WorkspaceDropGapNaming.gap(for: drag, list: list, at: slot, items: items) { aboveID, belowID in
            if case let .row(above)? = items[aboveID] { closes = above.workspace.group?.id }
            guard let finger, let frame else {
                // No finger: the lower half of the group's last row joins it.
                return proposal.rowID == aboveID && proposal.region == .after
            }
            guard let last = frame(aboveID) else { return false }
            let bottom: CGFloat = belowID.flatMap { id in
                frame(id).map { next -> CGFloat in
                    if case .group? = items[id] { return next.minY + next.height * 0.25 }
                    return next.midY
                }
            } ?? (last.maxY + last.height)
            return finger < (last.midY + bottom) / 2
        }
        // Out of the lane (gap: nil) the UIKit list refuses the place, with no line.
        guard let gap, list.indices.contains(slot) || slot == list.count, !list.isEmpty else { return nil }
        // The engine's target names a row of the section beside the slot (never the dragged row).
        let shown = slot < list.count ? ListDropProposal(rowID: list[slot], region: .before)
            : ListDropProposal(rowID: list[slot - 1], region: .after)
        return Accepted(proposal: shown, gap: gap, into: nil, slot: slot, closes: closes)
    }

    /// The UIKit list's destination: the count of the section's rows (without the dragged one) whose middle is above
    /// the finger.
    static func fingerSlot(_ finger: CGFloat, list: [String], frame: (String) -> CGRect?) -> Int {
        var low = 0, high = list.count
        while low < high {
            let mid = (low + high) / 2
            if let cell = frame(list[mid]), cell.midY < finger { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// Whether a drop at `accepted` changes the row's place or its group (the UIKit list's `moves`): anywhere but its
    /// own slot, or at its own slot when the gap there joins or leaves the group above.
    static func moves(_ accepted: Accepted, own: Int?, group: String?) -> Bool {
        if accepted.into != nil { return true }
        guard let slot = accepted.slot else { return false }
        return own != slot || accepted.closes.map { (accepted.gap.inner ? $0 : nil) != group } == true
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

/// A drop's send, carried into the timer's closure.
private final class DropSend: @unchecked Sendable {
    let send: () -> Void
    init(_ send: @escaping () -> Void) { self.send = send }
}
#endif
