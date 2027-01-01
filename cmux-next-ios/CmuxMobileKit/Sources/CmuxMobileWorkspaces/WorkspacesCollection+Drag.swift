#if os(iOS)
import CmuxMobileModel
import OSLog
import UIKit

private let dragLog = Logger(subsystem: "dev.cmux.mobile", category: "workspaces-drag")

/// Drag to reorder in the Workspaces list (cmux-next-ios/docs/workspace-drag-reorder.md).
///
/// A long press shows the row's menu; moving the finger lifts the row (UIKit's menu-to-drag
/// hand-off). The rows part where it may land: its own Mac's rows, in its own tier (Pinned or the
/// list), never Needs You, a search or Group by Folder (the owner's `canDrag`). From the lift to
/// the drop the list holds every model it is handed, so no row moves under the finger (the rows
/// stay still and a line marks the gap the finger is over; UIKit's moving placeholder is not
/// used, its destination flipped back to the row's own place); it shows
/// every page of the list once at the lift, so any place can be reached.
///
/// The drop moves the row into the gap in the same frame, then hands the gap to the owner. Until a
/// model shows the row where it was dropped (the Mac's order with the drop, drawn at once), the
/// list keeps holding: a model from before the drop never pulls the row back. A refusal, or no
/// such model in `settleLimit`, shows the model as it is, animated: the row slides to the Mac's place.
/// Once a model shows the drop, the list still holds any model that does not until the Mac answers,
/// so a refusal's model slides the row back after the answer, never as a plain reorder before it.
struct RowDrag {
    /// The dragged row's item id and its value.
    var id: String
    var item: WorkspacesListItem
    var section: String
    /// The gap the finger is over now, its rows around it and the item before which it opens.
    var gap: WorkspaceDropGap?
    var destination: IndexPath?
    /// The finger is on a group header's middle: that header's item id.
    var intoHeader: String?
    /// A drop at the finger changes the row's place or its group (false at its own place, same group).
    var moves = false
    /// The last gap the Mac's rules were asked about, and whether it refuses it.
    var checked: WorkspaceDropGap?
    var refused = false
    /// The session began moving (the menu went): models are held from here.
    var began = false
    var dropped = false
}

/// After a drop: the place the list shows the row at, until a model shows it there too.
struct DropSettle {
    var id: String
    /// The items right before and after the row as the list shows it; nil at an end.
    var above: String?
    var below: String?
    /// Dropped into a collapsed group: no model shows the row.
    var hidden: Bool
    var deadline: CFTimeInterval
    /// The Mac refused it, or it could not be sent: the next model shows at once, animated.
    var refused = false
    /// The Mac took it: the next model that shows the drop ends the wait.
    var answered = false
}

extension WorkspacesListController: UICollectionViewDragDelegate, UICollectionViewDropDelegate {
    /// How long the list waits after a drop for a model that shows it before showing the model it has.
    static let settleLimit: CFTimeInterval = 4

    func enableRowDrag(_ view: UICollectionView) {
        view.dragDelegate = self
        view.dropDelegate = self
        // Off by default on iPhone.
        view.dragInteractionEnabled = true
        // The line follows the finger in the frame it moves (`followDrop`); UIKit's placeholder
        // is not used, so its cadence only decides how often UIKit asks.
        view.reorderingCadence = .immediate
    }

    // MARK: Holding models

    /// Whether the model waiting must wait more: a drag is on, or the list shows a drop no model
    /// shows yet. Releasing it animates the change.
    func holdsForRowDrag() -> Bool {
        if let drag = rowDrag, drag.began || drag.dropped { return true }
        guard let settle = dropSettle else { return false }
        let now = CACurrentMediaTime()
        let shows = pending.map { Self.shows(settle, in: $0.sections) } ?? true
        let waiting = !settle.refused && now < settle.deadline
        if waiting, !shows {
            scheduleSettleCheck(at: settle.deadline)
            return true
        }
        // Shown where it was dropped, and the Mac has not answered yet: this model shows, and the
        // wait goes on (a later model without the drop is held until the answer).
        if waiting, !settle.answered { return false }
        // Answered and shown, refused, or past the limit: the model as it is. A model that still
        // differs (the Mac's own place for it, or the place before a refusal) slides there.
        if !shows {
            pendingAnimated = true
            dragLog.debug("drop settled elsewhere: \(settle.id, privacy: .public) refused=\(settle.refused)")
        }
        endSettle()
        return false
    }

    private func endSettle() {
        dropSettle = nil
        dropSettleTimer?.invalidate()
        dropSettleTimer = nil
    }

    /// Whether `sections` show the row where the list showed it dropped.
    static func shows(_ settle: DropSettle, in sections: [ListSectionIDs]) -> Bool {
        for section in sections {
            guard let at = section.items.firstIndex(of: settle.id) else { continue }
            if settle.hidden { return false }
            let above = at > 0 ? section.items[at - 1] : nil
            let below = at + 1 < section.items.count ? section.items[at + 1] : nil
            return above == settle.above || below == settle.below
        }
        return settle.hidden
    }

    private func scheduleSettleCheck(at deadline: CFTimeInterval) {
        if let timer = dropSettleTimer {
            // A deadline moved earlier (an accepted answer) gets its own check.
            guard timer.fireDate.timeIntervalSinceNow > deadline - CACurrentMediaTime() + 0.01 else { return }
            timer.invalidate()
            dropSettleTimer = nil
        }
        let delay = max(0.05, deadline - CACurrentMediaTime())
        dropSettleTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.dropSettleTimer = nil
                self.releaseHeldModel()
            }
        }
    }

    /// Applies the model held for a drag or a drop, if any.
    func releaseHeldModel() {
        guard pending != nil else { return }
        applyPending()
    }

    /// The owner's answer for a drop. Taken: the Mac's document read after it is the model now (or
    /// the next one). Refused, not sent or nothing to move: the model it has shows at once, animated;
    /// with no model waiting, the last one handed over (the list moved the row itself).
    func dropAnswered(id: String, accepted: Bool) {
        guard var settle = dropSettle, settle.id == id else { return }
        if accepted {
            settle.answered = true
            settle.deadline = min(settle.deadline, CACurrentMediaTime() + 0.6)
            dropSettle = settle
            if pending == nil {
                // The list shows the drop and no model waits: nothing left to settle.
                endSettle()
            } else {
                releaseHeldModel()
                if dropSettle != nil { scheduleSettleCheck(at: settle.deadline) }
            }
            return
        }
        settle.refused = true
        dropSettle = settle
        if pending == nil, let last = lastModel {
            pending = last
            forgetShownModel()
        }
        pendingAnimated = true
        if pending != nil { applyPending() } else { endSettle() }
    }

    // MARK: Lanes

    /// Whether `id` (an item of `section`) is a place the dragged row may land next to: a row of its
    /// Mac in its tier, or (in the list) a group header of its Mac.
    private func inLane(_ id: String, of drag: RowDrag, section: String) -> Bool {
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
    private func neighbor(_ id: String) -> WorkspaceDropGap.Neighbor? {
        switch items[id] {
        case let .row(model)?: .workspace(model.workspace.id)
        case let .group(header)?: .group(header.group.id, open: !header.group.isCollapsed)
        default: nil
        }
    }

    /// The section's items with the dragged row taken out (where the gap is counted).
    private func itemsWithout(_ drag: RowDrag, in section: String) -> [String]? {
        shownSections.first { $0.id == section }.map { $0.items.filter { $0 != drag.id } }
    }

    /// The gap at `destination` (in the list as it will be: without the dragged row), if the row
    /// may land there. `location`: the finger, for the half of a gap that closes a group.
    private func gap(for drag: RowDrag, at destination: IndexPath, location: CGPoint, in view: UICollectionView,
                     closes closesGroup: inout String?) -> WorkspaceDropGap? {
        closesGroup = nil
        guard let dataSource, let section = dataSource.sectionIdentifier(for: destination.section),
              let list = itemsWithout(drag, in: section) else { return nil }
        let at = min(max(destination.item, 0), list.count)
        let lane = list.indices.filter { inLane(list[$0], of: drag, section: section) }
        guard let first = lane.first, let last = lane.last, at >= first, at <= last + 1 else { return nil }
        let aboveID = at > 0 && inLane(list[at - 1], of: drag, section: section) ? list[at - 1] : nil
        let belowID = at < list.count && inLane(list[at], of: drag, section: section) ? list[at] : nil
        // Rows of another lane on both sides: no place of this row's.
        guard aboveID != nil || belowID != nil else { return nil }
        var gap = WorkspaceDropGap(above: aboveID.flatMap(neighbor), below: belowID.flatMap(neighbor))
        // A gap that closes a group (under its last member, over a row outside it): the upper half
        // joins the group, the lower half stays out (the Mac's card edge).
        if let aboveID, case let .row(above)? = items[aboveID], let group = above.workspace.group {
            let belowGroup: String? = belowID.flatMap { id in
                if case let .row(model)? = items[id] { return model.workspace.group?.id }
                return nil
            }
            let closes = belowID == nil || belowGroup != group.id
            if closes, let last = frame(of: aboveID, in: view) {
                // The finger is in this gap from the last member's middle down to the next row's
                // middle (a group header's: the top of its "into" band). The split is that
                // stretch's middle, so leaving the group gets as much room as joining it, also
                // when the next row is another group's header.
                let bottom: CGFloat = belowID.flatMap { id in
                    frame(of: id, in: view).map { next -> CGFloat in
                        if case .group? = items[id] { return next.minY + next.height * 0.25 }
                        return next.midY
                    }
                } ?? (last.maxY + last.height)
                gap.inner = location.y < (last.midY + bottom) / 2
                closesGroup = group.id
            }
        }
        return gap
    }

    private func frame(of id: String, in view: UICollectionView) -> CGRect? {
        guard let path = dataSource?.indexPath(for: id) else { return nil }
        return view.cellForItem(at: path)?.frame ?? view.layoutAttributesForItem(at: path)?.frame
    }

    /// The group header under the finger's middle band (into the group), in the dragged row's lane.
    private func header(at location: CGPoint, for drag: RowDrag, in view: UICollectionView) -> String? {
        guard let path = view.indexPathForItem(at: location), let id = dataSource?.itemIdentifier(for: path),
              let section = dataSource?.sectionIdentifier(for: path.section), case .group? = items[id],
              inLane(id, of: drag, section: section), let frame = view.cellForItem(at: path)?.frame, frame.height > 0 else { return nil }
        let fraction = (location.y - frame.minY) / frame.height
        // The Mac's band, 25% to 75%; once in, it holds to 10% and 90% so the gap opening under the
        // header does not flip the target back and forth at its edge.
        let band: ClosedRange<CGFloat> = drag.intoHeader == id ? 0.1...0.9 : 0.25...0.75
        return band.contains(fraction) ? id : nil
    }

    // MARK: Drag

    func collectionView(_ collectionView: UICollectionView, itemsForBeginning session: UIDragSession,
                        at indexPath: IndexPath) -> [UIDragItem] {
        // A lift that never began (the menu stayed and closed) leaves no drag behind.
        guard rowDrag.map({ $0.began || $0.dropped }) != true, let dataSource, let id = dataSource.itemIdentifier(for: indexPath),
              let section = dataSource.sectionIdentifier(for: indexPath.section), let item = items[id], case .row = item,
              actions?.canDrag?(section, item) == true else {
            dragLog.debug("lift refused at \(indexPath, privacy: .public) held=\(self.rowDrag != nil)")
            return []
        }
        dragLog.debug("lift \(id, privacy: .public) in \(section, privacy: .public)")
        let provider = NSItemProvider()
        let dragItem = UIDragItem(itemProvider: provider)
        dragItem.localObject = id
        rowDrag = RowDrag(id: id, item: item, section: section)
        return [dragItem]
    }

    func collectionView(_ collectionView: UICollectionView, itemsForAddingTo session: UIDragSession, at indexPath: IndexPath,
                        point: CGPoint) -> [UIDragItem] {
        // One row at a time.
        []
    }

    func collectionView(_ collectionView: UICollectionView, dragPreviewParametersForItemAt indexPath: IndexPath) -> UIDragPreviewParameters? {
        guard let cell = collectionView.cellForItem(at: indexPath) else { return nil }
        let parameters = UIDragPreviewParameters()
        parameters.visiblePath = UIBezierPath(roundedRect: cell.bounds, cornerRadius: 12)
        parameters.backgroundColor = .systemBackground
        return parameters
    }

    func collectionView(_ collectionView: UICollectionView, dragSessionIsRestrictedToDraggingApplication session: UIDragSession) -> Bool {
        true
    }

    func collectionView(_ collectionView: UICollectionView, dragSessionAllowsMoveOperation session: UIDragSession) -> Bool { true }

    func collectionView(_ collectionView: UICollectionView, dragSessionWillBegin session: UIDragSession) {
        dragLog.debug("drag began held=\(self.rowDrag != nil)")
        guard var drag = rowDrag else { return }
        drag.began = true
        rowDrag = drag
        showEveryPageForDrag()
        rowDragBegan += 1
    }

    func collectionView(_ collectionView: UICollectionView, dragSessionDidEnd session: UIDragSession) {
        dragLog.debug("drag ended dropped=\(self.rowDrag?.dropped == true)")
        rowDrag = nil
        stopFollowingDrop()
        clearIntoHighlight()
        // What was held shows now, unless a drop waits for a model that shows it (`dropSettle`).
        releaseHeldModel()
    }

    /// Every page at once, so the drag reaches any row: one model built and applied as the drag
    /// starts (a list shown whole already builds nothing).
    private func showEveryPageForDrag() {
        guard let window = pageWindow, hasMore || window.lowerBound > 0,
              let model = actions?.modelForPages?(0..<WorkspacesListPages.wholeListPages) else { return }
        let held = rowDrag
        rowDrag?.began = false
        pending = model
        applyPending()
        rowDrag = held
        dragLog.debug("drag showed every page: \(model.sections.reduce(0) { $0 + $1.items.count }) items")
    }

    // MARK: Drop

    func collectionView(_ collectionView: UICollectionView, canHandle session: UIDropSession) -> Bool {
        session.localDragSession != nil && rowDrag != nil
    }

    func collectionView(_ collectionView: UICollectionView, dropSessionDidUpdate session: UIDropSession,
                        withDestinationIndexPath destinationIndexPath: IndexPath?) -> UICollectionViewDropProposal {
        followDrop(session)
        return target(session, in: collectionView)
    }

    /// The gap under the finger, its line and the header it names, from where the finger is now.
    /// UIKit asks less often than the finger moves (a fast drag, the list scrolling under a still
    /// finger), so a display link asks too (`followDrop`): the line moves in the finger's frame.
    @discardableResult
    func target(_ session: UIDropSession, in collectionView: UICollectionView) -> UICollectionViewDropProposal {
        followedLocation = session.location(in: collectionView)
        guard var drag = rowDrag, session.localDragSession != nil else {
            return UICollectionViewDropProposal(operation: .forbidden)
        }
        let location = session.location(in: collectionView)
        if let into = header(at: location, for: drag, in: collectionView), case let .group(header)? = items[into] {
            clearDropLine()
            drag.intoHeader = into
            drag.gap = WorkspaceDropGap(into: header.group.id)
            drag.destination = dataSource?.indexPath(for: into)
            if refuses(&drag) {
                clearIntoHighlight()
                return UICollectionViewDropProposal(operation: .forbidden)
            }
            rowDrag = drag
            highlightInto(into)
            return UICollectionViewDropProposal(operation: .move, intent: .insertIntoDestinationIndexPath)
        }
        clearIntoHighlight()
        drag.intoHeader = nil
        // The list never opens a gap under the finger: UIKit's moving placeholder put the dragged
        // row's own cell back under the finger, and its destination flipped between the gap and the
        // row's own place (pair dogfood, 2026-12-19). The rows stay still; the gap is the finger's
        // place among them, shown by a line, as on the Mac.
        let destination = self.destination(at: location, for: drag, in: collectionView)
        if destination != drag.destination {
            dragLog.debug("gap y=\(Int(location.y)) at=\(destination.map { "\($0)" } ?? "-", privacy: .public)")
        }
        var closes: String?
        guard let destination, let gap = gap(for: drag, at: destination, location: location, in: collectionView, closes: &closes) else {
            clearDropLine()
            drag.gap = nil
            drag.destination = nil
            drag.moves = false
            rowDrag = drag
            return UICollectionViewDropProposal(operation: .forbidden)
        }
        let own = ownIndex(of: drag) == destination.item
        drag.gap = gap
        drag.destination = destination
        drag.moves = !own || closes.map { (gap.inner ? $0 : nil) != draggedGroup(drag) } == true
        rowDrag = drag
        guard drag.moves else {
            // Its own place, its own group: no line, the drop leaves the row as it is.
            clearDropLine()
            return UICollectionViewDropProposal(operation: .move, intent: .unspecified)
        }
        if refuses(&drag) {
            // A place the Mac does not take (a pin into an archived group, Pinned's edge): no
            // line, and letting go there puts the row back, as on the Mac.
            clearDropLine()
            clearIntoHighlight()
            return UICollectionViewDropProposal(operation: .forbidden)
        }
        showDropLine(for: drag, at: destination.item, inner: gap.inner, own: own, in: collectionView)
        if gap.inner, case let .workspace(above)? = gap.above { highlightGroup(ofWorkspace: above) }
        return UICollectionViewDropProposal(operation: .move, intent: .unspecified)
    }

    /// Whether the Mac refuses the drop at `drag.gap`, asked once per gap; a refused gap is
    /// cleared from `drag` (stored), so letting go there sends nothing.
    private func refuses(_ drag: inout RowDrag) -> Bool {
        guard let gap = drag.gap else { return false }
        if drag.checked != gap {
            drag.checked = gap
            drag.refused = actions?.refusesDrop?(drag.item, gap) == true
            if drag.refused { dragLog.debug("gap refused by the Mac's rules: \(String(describing: gap), privacy: .public)") }
        }
        guard drag.refused else {
            rowDrag = drag
            return false
        }
        drag.gap = nil
        drag.destination = nil
        drag.intoHeader = nil
        drag.moves = false
        rowDrag = drag
        return true
    }

    /// The finger's place in the dragged row's section, counted in the section without the row:
    /// the rows whose middle is above the finger. Nil when the section is not shown.
    func destination(at location: CGPoint, for drag: RowDrag, in view: UICollectionView) -> IndexPath? {
        guard let section = shownSections.firstIndex(where: { $0.id == drag.section }),
              let list = itemsWithout(drag, in: drag.section) else { return nil }
        // Rows sit in order down the list: the first whose middle is under the finger.
        var low = 0, high = list.count
        while low < high {
            let mid = (low + high) / 2
            if let frame = frame(of: list[mid], in: view), frame.midY < location.y { low = mid + 1 } else { high = mid }
        }
        return IndexPath(item: low, section: section)
    }

    /// The dragged row's index in its section as shown (the gap at its own place has this index).
    private func ownIndex(of drag: RowDrag) -> Int? {
        shownSections.first { $0.id == drag.section }?.items.firstIndex(of: drag.id)
    }

    private func draggedGroup(_ drag: RowDrag) -> String? {
        if case let .row(model) = drag.item { return model.workspace.group?.id }
        return nil
    }

    func collectionView(_ collectionView: UICollectionView, dropSessionDidExit session: UIDropSession) {
        stopFollowingDrop()
        clearIntoHighlight()
        clearDropLine()
    }

    func collectionView(_ collectionView: UICollectionView, dropSessionDidEnd session: UIDropSession) {
        stopFollowingDrop()
        clearIntoHighlight()
        clearDropLine()
    }

    func collectionView(_ collectionView: UICollectionView, performDropWith coordinator: UICollectionViewDropCoordinator) {
        stopFollowingDrop()
        // Where the finger let go: the gap the line showed in its last frame.
        if let collectionView = self.collectionView { target(coordinator.session, in: collectionView) }
        clearIntoHighlight()
        clearDropLine()
        dragLog.debug("perform drop gap=\(self.rowDrag?.gap != nil) destination=\(self.rowDrag?.destination.map { "\($0)" } ?? "-", privacy: .public)")
        guard var drag = rowDrag, let gap = drag.gap, let dataSource, let dragItem = coordinator.items.first?.dragItem,
              let section = shownSections.firstIndex(where: { $0.id == drag.section }) else {
            dragLog.debug("drop dropped: items=\(coordinator.items.count) section=\(self.rowDrag?.section ?? "-", privacy: .public) shown=\(self.shownSections.map(\.id), privacy: .public)")
            return
        }
        drag.dropped = true
        rowDrag = drag
        var sections = shownSections
        var list = sections[section].items.filter { $0 != drag.id }
        var hidden = false
        let headerPath = drag.intoHeader.flatMap { dataSource.indexPath(for: $0) }
        if let into = drag.intoHeader, case let .group(header)? = items[into], let at = list.firstIndex(of: into) {
            if header.group.isCollapsed {
                // Into a folded group: the row folds away with it.
                hidden = true
            } else {
                // Into an open group: after its last row shown.
                var end = at + 1
                while end < list.count, case let .row(model)? = items[list[end]], model.workspace.group?.id == header.group.id { end += 1 }
                list.insert(drag.id, at: end)
            }
        } else if let destination = drag.destination {
            list.insert(drag.id, at: min(max(destination.item, 0), list.count))
        } else {
            list = sections[section].items
        }
        sections[section].items = list
        let at = list.firstIndex(of: drag.id)
        let settle = DropSettle(id: drag.id, above: at.flatMap { $0 > 0 ? list[$0 - 1] : nil },
                                below: at.flatMap { $0 + 1 < list.count ? list[$0 + 1] : nil }, hidden: hidden,
                                deadline: CACurrentMediaTime() + Self.settleLimit)
        let reordered = sections != shownSections
        // At its own place a drop can still move the row into or out of the group above it.
        let moved = reordered || (drag.intoHeader == nil && drag.moves)
        if reordered {
            // The row lands in the gap in this frame.
            showDropped(sections)
            if hidden {
                items[drag.id] = nil
            }
        }
        if hidden, let headerPath, let cell = collectionView.cellForItem(at: headerPath) {
            coordinator.drop(dragItem, intoItemAt: headerPath, rect: cell.bounds.insetBy(dx: cell.bounds.width / 3, dy: 4))
        } else if let path = dataSource.indexPath(for: drag.id) {
            coordinator.drop(dragItem, toItemAt: path)
        }
        guard moved, !gap.isOwnPlace(of: workspaceID(drag)) else {
            dragLog.debug("drop not sent: moved=\(moved) own=\(gap.isOwnPlace(of: self.workspaceID(drag))) above=\(String(describing: gap.above), privacy: .public) below=\(String(describing: gap.below), privacy: .public)")
            return
        }
        dropSettle = settle
        rowDropCount += 1
        dragLog.debug("drop \(drag.id, privacy: .public) inner=\(gap.inner) into=\(gap.into ?? "-", privacy: .public)")
        let id = drag.id
        actions?.drop?(drag.item, gap) { [weak self] accepted in self?.dropAnswered(id: id, accepted: accepted) }
    }

    /// Shows `sections` (the shown order with the dropped row moved) at once, with no model.
    func showDropped(_ sections: [ListSectionIDs]) {
        guard let dataSource else { return }
        var snapshot = NSDiffableDataSourceSnapshot<String, String>()
        for section in sections {
            snapshot.appendSections([section.id])
            snapshot.appendItems(section.items, toSection: section.id)
        }
        shownSections = sections
        deferredSections = nil
        // The order shown is no model's now: the next one is compared whole.
        forgetShownModel()
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    private func workspaceID(_ drag: RowDrag) -> String {
        if case let .row(model) = drag.item { return model.workspace.id }
        return ""
    }

    // MARK: Following the finger

    /// Asks for the gap once a display frame while the drop session is over the list, when the
    /// finger (or the list under it) moved since the last ask.
    private func followDrop(_ session: UIDropSession) {
        followedSession = session
        guard dropFollower == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(followDropFrame))
        link.add(to: .main, forMode: .common)
        dropFollower = link
    }

    @objc private func followDropFrame() {
        guard let session = followedSession, let collectionView, rowDrag?.began == true else {
            stopFollowingDrop()
            return
        }
        guard session.location(in: collectionView) != followedLocation else { return }
        target(session, in: collectionView)
    }

    func stopFollowingDrop() {
        dropFollower?.invalidate()
        dropFollower = nil
        followedSession = nil
        followedLocation = nil
    }

    // MARK: Into a group: its header says so

    private func highlightInto(_ headerID: String) {
        guard let path = dataSource?.indexPath(for: headerID), let cell = collectionView?.cellForItem(at: path) else { return }
        showHighlight(on: cell)
    }

    private func highlightGroup(ofWorkspace workspaceID: String) {
        guard let row = items[WorkspacesListModel.rowID(workspaceID)], case let .row(model) = row, let group = model.workspace.group,
              let header = shownSections.lazy.flatMap(\.items).first(where: { id in
                  if case let .group(h)? = items[id] { return h.group.id == group.id && h.macID == model.workspace.macID }
                  return false
              }),
              let path = dataSource?.indexPath(for: header), let cell = collectionView?.cellForItem(at: path) else {
            clearIntoHighlight()
            return
        }
        showHighlight(on: cell)
    }

    private func showHighlight(on cell: UICollectionViewCell) {
        if let shown = intoHighlight, shown.superview === cell.contentView { return }
        clearIntoHighlight()
        let view = UIView(frame: cell.contentView.bounds.insetBy(dx: 8, dy: 2))
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.isUserInteractionEnabled = false
        view.backgroundColor = UIColor.tintColor.withAlphaComponent(0.14)
        view.layer.cornerRadius = 10
        view.layer.cornerCurve = .continuous
        view.accessibilityIdentifier = "workspaces.drop.into"
        cell.contentView.addSubview(view)
        intoHighlight = view
    }

    // MARK: Between rows: a line says where

    /// A line in the gap before item `at` of the dragged row's section (counted without the row).
    /// `own`: the gap is the row's own place (its cell still between the rows around it).
    private func showDropLine(for drag: RowDrag, at: Int, inner: Bool, own: Bool, in view: UICollectionView) {
        guard let list = itemsWithout(drag, in: drag.section) else { return }
        let above = at > 0 ? frame(of: list[at - 1], in: view) : nil
        let below = at < list.count ? frame(of: list[at], in: view) : nil
        let cell = own ? frame(of: drag.id, in: view) : nil
        guard let y = Self.dropLineY(above: above, below: below, own: cell, inner: inner) else {
            clearDropLine()
            return
        }
        let leading: CGFloat = inner ? 44 : 20
        let line = dropLine ?? {
            let line = UIView()
            line.isUserInteractionEnabled = false
            line.backgroundColor = .tintColor
            line.layer.cornerRadius = 1.5
            line.layer.zPosition = 1000
            line.accessibilityIdentifier = "workspaces.drop.line"
            view.addSubview(line)
            dropLine = line
            return line
        }()
        line.frame = CGRect(x: leading, y: y - 1.5, width: max(view.bounds.width - leading - 20, 0), height: 3)
    }

    /// The line's middle: between the rows around the gap, or at the edge of the one there is. At
    /// the row's own place (`own`, its cell) the line is at that cell's edge, never across its
    /// middle: the top edge to join the group above it (`inner`), the bottom edge to leave it.
    static func dropLineY(above: CGRect?, below: CGRect?, own: CGRect? = nil, inner: Bool = false) -> CGFloat? {
        if let own { return inner ? own.minY : own.maxY }
        return switch (above, below) {
        case let (above?, below?): (above.maxY + below.minY) / 2
        case let (above?, nil): above.maxY
        case let (nil, below?): below.minY
        case (nil, nil): nil
        }
    }

    func clearDropLine() {
        dropLine?.removeFromSuperview()
        dropLine = nil
    }

    func clearIntoHighlight() {
        intoHighlight?.removeFromSuperview()
        intoHighlight = nil
    }
}
#endif
