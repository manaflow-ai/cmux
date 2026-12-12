import AppKit
import CmuxNextDesign

/// One item or section drag in a region (R77).
final class SidebarRegionDrag {
    let subject: SidebarRegionDragSubject
    let lift: DragLiftView
    /// Where the pointer grabbed the card, from its origin.
    let grab: CGPoint
    /// The card follows the pointer sideways too (an item of a flowed section).
    let followsBothAxes: Bool
    /// The subject's own views, hidden under the card until it lands.
    let hidden: [NSView]
    /// A workspace item over the workspace list: the drop takes it out of the band.
    var dropsToList = false
    /// An item the App removes on a drag out, beside the sidebar: the drop removes it.
    var removesOnDrop = false
    /// The app's release monitor while this drag is the region's (`followPointerEnd`).
    var pointerEnd: Any?
    /// The trackpad tick each time the band's order under the card changes (`DragReorderHaptics`): the sections'
    /// ids and item ids, so a tile, row or section moving one place is one tap; leaving the band for the list changes depth.
    var haptics = DragReorderHaptics<[[String]]>(pattern: { previous, next in
        previous.joined().count == next.joined().count ? .alignment : .levelChange
    })

    init(subject: SidebarRegionDragSubject, lift: DragLiftView, grab: CGPoint, followsBothAxes: Bool, hidden: [NSView]) {
        self.subject = subject
        self.lift = lift
        self.grab = grab
        self.followsBothAxes = followsBothAxes
        self.hidden = hidden
    }

    /// Whether a drag of `subject` moves on both axes: an item whose
    /// section flows (tiles, a grid, one line) has neighbors beside it, so
    /// its card follows the pointer sideways; list rows and section
    /// headers only move up and down.
    static func followsBothAxes(_ subject: SidebarRegionDragSubject, sections: [LayoutSection], look: SectionsLookVariant) -> Bool {
        guard case let .item(id) = subject, let (s, _) = SidebarLayoutReducer.locate(id, in: sections) else { return false }
        return SectionFlow.mode(sections[s], look: look) != nil
    }
}

// The item sections reorder in place like the workspace list (R77, one
// drag model: SidebarRegionReorder for the order, SidebarReorderLift for
// the card): the region shows the moved order while the card follows the
// pointer, and the drop sends that order once.
extension SidebarRegionView {
    /// The sections in the order the region shows now.
    var displayedSections: [LayoutSection] { reorderSections ?? content?.sections ?? [] }

    /// A press moved (window points). True once a drag runs.
    func dragMoved(_ subject: SidebarRegionDragSubject, from start: NSPoint, _ event: NSEvent) -> Bool {
        guard allowsDrag, isMovable(subject) else { return false }
        // A section the list draws (the sidebar document): its item drags as any list row does, in the list's one drag.
        if let list = docList, case let .item(id) = subject {
            guard let section = content?.sections.first?.id else { return false }
            if docSpentPress == id { return true } // a cancelled drag: this press starts no other
            return list.dragTile(id, section: section.rawValue, in: self, from: start, event)
        }
        if docList != nil, case let .section(id) = subject,
           content?.sections.first(where: { $0.id == id })?.content != .app { return false }
        let point = convert(event.locationInWindow, from: nil)
        if reorder == nil {
            let origin = convert(start, from: nil)
            guard SidebarPress.movedPastThreshold(from: origin, to: point) else { return false }
            beginDrag(subject, at: origin)
        }
        updateDrag(to: point)
        return reorder != nil
    }

    func beginDrag(_ subject: SidebarRegionDragSubject, at point: NSPoint) {
        guard reorder == nil, let content, let frame = frame(of: subject) else { return }
        // The glass card is the only shape: the item under the pointer is pictured with no pointer fill.
        let pressed = subject.itemID.flatMap { itemViews[$0] }
        let card = pressed.map { item in item.atRest { snapshot(frame) } } ?? snapshot(frame)
        let hidden = views(of: subject)
        for view in hidden { view.alphaValue = 0 }
        let host = liftHost ?? self
        let lift = SidebarReorderLift.lift(card, frame: host.convert(frame, from: self), in: host)
        let both = SidebarRegionDrag.followsBothAxes(subject, sections: content.sections, look: content.look)
        reorder = SidebarRegionDrag(subject: subject, lift: lift, grab: CGPoint(x: point.x - frame.minX, y: point.y - frame.minY),
                                    followsBothAxes: both, hidden: hidden)
        reorderSections = content.sections
        if case .item = subject { reorder?.haptics.update(Self.hapticSlot(content.sections)) }
    }

    /// The order a region drag's tick reads: each section's id, then its item ids, in place.
    static func hapticSlot(_ sections: [LayoutSection]?) -> [[String]]? {
        sections.map { $0.map { [$0.id.rawValue] + $0.items.map(\.id.rawValue) } }
    }

    func updateDrag(to point: NSPoint) {
        guard let drag = reorder, let sections = reorderSections else { return }
        // The card lives in the lift host; it is placed and read back in this region's coordinates.
        let host = drag.lift.superview ?? self
        let origin = host.convert(CGPoint(x: point.x - drag.grab.x, y: point.y - drag.grab.y), from: self)
        if drag.followsBothAxes {
            SidebarReorderLift.follow(drag.lift, origin: origin, visible: host.visibleRect)
        } else {
            SidebarReorderLift.follow(drag.lift, top: origin.y, visible: host.visibleRect)
        }
        if holdsDragOut(drag, at: convert(point, to: nil)) { return } // the band keeps its order; a release out there removes the item
        if case let .section(id) = drag.subject,
           sectionDropTarget?(id, convert(point, to: nil)) != nil { return }
        if isWorkspaceItem(drag.subject), let probe = dropToListProbe {
            drag.dropsToList = probe(convert(point, to: nil))
            if drag.dropsToList {
                // Over the list the band shows the drop's outcome: itself
                // without the tile (cx-odqn: no flight back, no gap after).
                let without = content?.sections.map { section in
                    var section = section
                    section.items.removeAll { $0.id == drag.subject.itemID }
                    return section
                }
                if reorderSections != without {
                    reorderSections = without
                    drag.haptics.update(Self.hapticSlot(without))
                    relayout(animated: true)
                }
                return
            }
        }
        let card = convert(drag.lift.frame, from: host)
        // The card's middle decides (as the list, nxdog30): what it covers more than half of makes way.
        // Sideways, the card's middle decides too, so a tile makes way when the card covers half of it.
        let probe = CGPoint(x: drag.followsBothAxes ? card.midX : point.x, y: card.midY)
        guard let moved = SidebarRegionReorder.move(drag.subject, at: probe, display: layoutResult, sections: sections) else { return }
        reorderSections = moved
        if case .item = drag.subject { drag.haptics.update(Self.hapticSlot(moved)) }
        relayout(animated: true)
    }

    /// Ends the drag released at `windowPoint` (a tile's mouse-up): the release, not the last move, decides
    /// whether an item the App removes on a drag out comes off. Nil: no release point (a programmatic end).
    func finishDrag(at windowPoint: NSPoint? = nil) {
        if reorder == nil, let list = docList {
            docSpentPress = nil
            if list.drag?.tileSource != nil { list.finishDrag(at: windowPoint) }
            endDocPress()
            return
        }
        guard let drag = reorder else { return }
        if let windowPoint { _ = holdsDragOut(drag, at: windowPoint) }
        let sectionMove: SidebarLayoutOp? = if case let .section(id) = drag.subject, let windowPoint {
            sectionDropTarget?(id, windowPoint)
        } else { nil }
        reorder = nil
        _ = dropToListProbe?(nil)
        if case let .section(id) = drag.subject { _ = sectionDropTarget?(id, nil) }
        if let sectionMove {
            // The shared document applies the move. Keep the source's own
            // content until that change arrives; the lift ends on release.
            reorderSections = nil
            drag.lift.removeFromSuperview()
            for view in drag.hidden { view.alphaValue = 1 }
            onSectionDrop?(sectionMove)
            return
        }
        if drag.dropsToList, case let .item(id) = drag.subject {
            // The document moves the item into the list (no remove): the band shows it until the move lands.
            onDropToList?(id)
            return land(drag)
        }
        if drag.removesOnDrop, case let .item(id) = drag.subject {
            onDragOutRemove?(id.rawValue)
            return land(drag)
        }
        if let sections = reorderSections, sections != content?.sections { onReorder?(drag.subject, sections) }
        land(drag)
    }

    /// The list's drag let the press go: the tile shows again (or leaves, when its section no longer holds it).
    func endDocPress() {
        guard let id = docPressedItem else { return }
        docPressedItem = nil
        itemViews[id]?.alphaValue = 1
        if let content { update(content, width: bounds.width) }
        relayout(animated: false)
    }

    /// A new press on an item: a drag the last press left held (its release went to another window) is
    /// cancelled, here or in the list that draws this region, as a press on the list's rows does.
    func endStaleDrag() {
        guard let docList else { return cancelDrag() }
        docList.endPointerGesture()
        // The old press's release never comes: its tile shows again and the new press may drag.
        docSpentPress = nil
        endDocPress()
    }

    /// Whether `subject` may be dragged, from its item's data (`LayoutItem.isMovable`): Home never is. A section is.
    func isMovable(_ subject: SidebarRegionDragSubject) -> Bool {
        guard case let .item(id) = subject else { return true }
        return content?.sections.lazy.flatMap(\.items).first { $0.id == id }?.isMovable ?? true
    }

    /// Whether one of the region's items holds a press whose release has not come.
    var holdsItemPress: Bool { itemViews.values.contains(where: \.holdsPress) }

    /// Ends every item press the region holds and the look it gave (the list's one gesture end): the pressed fills
    /// clear, a press the list's drag spent is free again, and a tile the list's drag held hidden shows, unless its
    /// card still flies home (`landingTile`: the landing shows it when it arrives).
    func endItemPresses(except landingTile: LayoutItemID? = nil) {
        for view in itemViews.values { view.endPress() }
        docSpentPress = nil
        if docPressedItem != landingTile { endDocPress() }
    }

    func cancelDrag() {
        guard let drag = reorder else { return }
        reorder = nil
        _ = dropToListProbe?(nil)
        if case let .section(id) = drag.subject { _ = sectionDropTarget?(id, nil) }
        reorderSections = nil
        relayout(animated: true)
        land(drag)
    }

    /// The card settles into the slot the region already shows (a tile
    /// dropped on the list has none there: it settles where it is); then
    /// the region shows its content again (by then the dropped order).
    private func land(_ drag: SidebarRegionDrag) {
        let host = drag.lift.superview ?? self
        SidebarReorderLift.land(drag.lift, at: frame(of: drag.subject).map { host.convert($0, from: self) }) { [weak self] in
            drag.lift.removeFromSuperview()
            for view in drag.hidden { view.alphaValue = 1 }
            guard let self, self.reorder == nil else { return }
            self.reorderSections = nil
            self.relayout(animated: true)
        }
    }

    /// A workspace tile or top row (drop-to-list unpins it); other items stay in the band.
    private func isWorkspaceItem(_ subject: SidebarRegionDragSubject) -> Bool {
        guard case let .item(id) = subject else { return false }
        return content?.sections.lazy.flatMap(\.items).first { $0.id == id }?.ref.kind == LayoutItemRef.workspaceKind
    }

    private func frame(of subject: SidebarRegionDragSubject) -> CGRect? {
        switch subject {
        // An item's card is its fill (`SidebarRegionRow.fillFrame`), as a workspace row's is; within the band's edges.
        case let .item(id): layoutResult.rows.first { SidebarRegionReorder.item(of: $0)?.0 == id }?.fillFrame.clippedX(to: bounds)
        case let .section(id): SidebarRegionReorder.frame(of: id, in: layoutResult)?.clippedX(to: bounds)
        }
    }

    private func views(of subject: SidebarRegionDragSubject) -> [NSView] {
        switch subject {
        case let .item(id):
            return itemViews[id].map { [$0] } ?? []
        case let .section(id):
            let items = displayedSections.first { $0.id == id }?.items.compactMap { itemViews[$0.id] } ?? []
            return [headerViews[id], appViews[id]].compactMap { $0 } + items
        }
    }

    /// What `frame` shows now, as the card's content.
    private func snapshot(_ frame: CGRect) -> NSView {
        let view = NSImageView()
        view.imageScaling = .scaleNone
        if let rep = bitmapImageRepForCachingDisplay(in: frame) {
            cacheDisplay(in: frame, to: rep)
            let image = NSImage(size: frame.size)
            image.addRepresentation(rep)
            view.image = image
        }
        return view
    }
}

extension SidebarRegionDragSubject {
    /// The dragged item, or nil for a section.
    var itemID: LayoutItemID? {
        if case let .item(id) = self { id } else { nil }
    }
}

extension SidebarRegionView {
    /// While an item the App removes on a drag out (`removesOnDragOut`) is past the sidebar's side edges (`windowPoint`),
    /// its card dims and a release there removes it. True while it is out there.
    func holdsDragOut(_ drag: SidebarRegionDrag, at windowPoint: NSPoint) -> Bool {
        guard case let .item(id) = drag.subject, removesOnDragOut?(id.rawValue) == true else { return false }
        let outside = SidebarDragOut.isBeside(windowPoint, sidebar: enclosingScrollView ?? self)
        if outside != drag.removesOnDrop { drag.removesOnDrop = outside; drag.lift.setRefused(outside) }
        return outside
    }
}
