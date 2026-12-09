public import AppKit
import CmuxNextDesign
import QuartzCore
// Phantom gap: the space an external drag (a tab or a whole group) opens,
// and its hit test.
extension TabStripView {
    // MARK: - Tabs

    /// Where a dragged tab would land if dropped at `screenPoint`, or nil
    /// when the point is not over this strip. Pure query: opens no gap. The tab is taken as held at its middle.
    ///
    /// `index` is a position in `model.orderedTabs` without the tab this strip
    /// handed off (if any), which is the final index for a move command.
    /// `groupID` is the group the tab would join. `ghostFrame` is the screen
    /// frame of the inline slot, for the session's ghost to collapse into.
    public func dropTarget(atScreenPoint screenPoint: CGPoint, verticalSlop: CGFloat? = nil) -> TabStripDropTarget? {
        target(atScreenPoint: screenPoint, verticalSlop: verticalSlop, groupWidth: nil)
    }

    /// Opens (or moves) a spring-animated gap for an external tab drag at
    /// `screenPoint` and returns the target. Closes the gap and returns nil
    /// when the point is not over this strip. Call on every pointer move.
    ///
    /// The gap is a tab of this strip: as wide as the strip's tabs are with one more, whatever width the dragged tab
    /// had in the strip it came from (as the common browsers do). So the drop moves and resizes no tab but the dropped
    /// one, and a wide tab's card never hides the narrower tabs it passes. The gap used to keep the dragged tab's own
    /// width: the strip laid its tabs out a second time at the drop, and a card far wider than the tabs under it
    /// covered the one it passed whole.
    ///
    /// `grab`: where along the tab the pointer holds it (`TabDragPayload.tab`). The gap opens where the tab so held
    /// stands (`resolvePhantom`), so a drop lands where the gap shows.
    @discardableResult
    public func updatePhantom(atScreenPoint screenPoint: CGPoint, grab: CGFloat = 0.5) -> TabStripDropTarget? {
        showPhantom(atScreenPoint: screenPoint, groupWidth: nil, grab: grab)
    }

    /// Call when the session commits a tab drop on this strip, before or
    /// right after sending the move command. The arriving tab takes over the
    /// phantom's geometry instead of growing in, and a tab this strip handed
    /// off reappears at the drop index at once (optimistic reorder).
    public func commitPhantom(tabID: TabID) {
        commitPhantom(tabID: tabID, from: nil)
    }

    /// `card`: where the drag's card of the tab stands at the release, in the tabs' clip (nil: no card). The arriving
    /// tab then starts at the card's left edge and width, not at the gap's. The card follows the pointer and takes the
    /// gap's width over frames: let go beside the gap, or before it has that width, a start at the gap showed one tab
    /// at two places and two widths, the card on its way to the gap and the tab under it on its way from there.
    func commitPhantom(tabID: TabID, from card: CGRect?) {
        phantomPoint = nil
        guard let index = dropPlaceholderIndex, let slot = result.slot(Self.placeholderID) else { return }
        let card = card.flatMap { $0.width > 0 ? $0 : nil }
        pendingDrop = (tabID, card.map { scrollMapping.contentX($0.minX, isPinned: false) } ?? slot.x, card?.width ?? slot.width)
        if detachedID == tabID {
            detachedID = nil
            var ids = displayed.map(\.id)
            ids.insert(tabID, at: min(index, ids.count))
            orderOverride = ids
            groups.membershipOverride.updateValue(dropPlaceholderGroup, forKey: tabID)
        }
        sync(fromModel: false)
    }

    // MARK: - Groups

    /// Opens (or moves) a group-sized gap for an external group drag.
    @discardableResult
    public func updateGroupPhantom(atScreenPoint screenPoint: CGPoint, width: CGFloat) -> TabStripDropTarget? {
        showPhantom(atScreenPoint: screenPoint, groupWidth: width)
    }

    /// Call when the session commits a group drop on this strip. A group
    /// this strip handed off reappears at the drop index at once.
    public func commitGroupPhantom(groupID: TabGroupID) {
        phantomPoint = nil
        guard let index = dropPlaceholderIndex else { return }
        if groups.detachedGroupID == groupID {
            groups.detachedGroupID = nil
            let members = model.orderedTabs.filter { $0.groupID == groupID }.map(\.id)
            var ids = displayed.map(\.id)
            ids.insert(contentsOf: members, at: min(index, ids.count))
            orderOverride = ids
        }
        dropPlaceholderIndex = nil
        dropPlaceholderGroup = nil
        groups.phantomWidth = nil
        sync(fromModel: false)
    }

    /// Closes the phantom gap with springs (the drag left or was cancelled).
    public func hidePhantom() {
        phantomPoint = nil
        guard dropPlaceholderIndex != nil, pendingDrop == nil else { return }
        dropPlaceholderIndex = nil
        dropPlaceholderGroup = nil
        groups.phantomWidth = nil
        relayout(animated: !reduceMotion)
    }

    // MARK: - Shared

    func showPhantom(atScreenPoint screenPoint: CGPoint, groupWidth: CGFloat?, grab: CGFloat = 0.5) -> TabStripDropTarget? {
        guard let target = target(atScreenPoint: screenPoint, verticalSlop: nil, groupWidth: groupWidth, grab: grab) else {
            hidePhantom()
            return nil
        }
        if let window { phantomPoint = convert(window.convertPoint(fromScreen: screenPoint), from: nil) }
        setHovered(nil)
        setHoveredChip(nil)
        hoverCards.dismiss(.action)
        if target.index != dropPlaceholderIndex || target.groupID != dropPlaceholderGroup || groupWidth != groups.phantomWidth {
            dropPlaceholderIndex = target.index
            dropPlaceholderGroup = target.groupID
            groups.phantomWidth = groupWidth
            relayout(animated: !reduceMotion)
        }
        return target
    }

    /// Autoscroll moved content under a still pointer: recompute the gap.
    func updatePhantomPosition(at point: CGPoint) {
        var grab: CGFloat = 0.5
        if case .tab(_, _, let held)? = groups.dropPayload { grab = held }
        let resolved = resolvePhantom(at: point, groupWidth: groups.phantomWidth, grab: grab)
        if resolved.index != dropPlaceholderIndex || resolved.groupID != dropPlaceholderGroup {
            dropPlaceholderIndex = resolved.index
            dropPlaceholderGroup = resolved.groupID
            relayout(animated: !reduceMotion)
        }
    }

    func target(atScreenPoint screenPoint: CGPoint, verticalSlop: CGFloat?, groupWidth: CGFloat?, grab: CGFloat = 0.5) -> TabStripDropTarget? {
        let verticalSlop = verticalSlop ?? Metrics.space4
        guard let window, !isHiddenOrHasHiddenAncestor else { return nil }
        let point = convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        guard point.x >= 0, point.x <= bounds.width, point.y >= -verticalSlop, point.y <= bounds.height + verticalSlop else {
            return nil
        }
        let resolved = resolvePhantom(at: point, groupWidth: groupWidth, grab: grab)
        var items = baseLayoutItems()
        let placeholder = TabLayoutItem(id: Self.placeholderID, groupID: resolved.groupID, fixedWidth: groupWidth)
        items.insertPlaceholder(placeholder, atTabIndex: resolved.index)
        let layout = TabLayoutEngine.layout(items: items, availableWidth: viewportWidth, style: model.style, metrics: metrics)
        guard let slot = layout.slot(Self.placeholderID) else { return nil }
        let offset = TabScrollMath.clamp(scrollOffset, contentWidth: layout.contentWidth, viewportWidth: viewportWidth)
        let mapping = TabScrollMapping(result: layout, viewportWidth: viewportWidth, minimumScrollable: metrics.minActiveTabWidth, offset: offset)
        let local = CGRect(x: mapping.viewX(slot.x, isPinned: false), y: tabTop, width: slot.width, height: min(metrics.tabHeight, bounds.height))
        let frameInWindow = tabsClip.convert(local, to: nil)
        return TabStripDropTarget(
            stripID: model.stripID,
            index: resolved.index,
            ghostFrame: window.convertToScreen(frameInWindow),
            groupID: resolved.groupID
        )
    }

    /// Layout items of the displayed tabs, without drags or gaps.
    func baseLayoutItems() -> [TabLayoutItem] {
        TabGroupOrdering.layoutItems(displayed, groups: groups.byID, selectedID: model.selectedID, chipWidths: groups.chipWidths())
    }

    /// Index (in `displayed`) and group for a gap at `point`. Tabs resolve
    /// group membership with hysteresis; groups only land between units.
    ///
    /// A tab's gap is where its card stands: the card is as wide as the gap and keeps the pointer at `grab` of its
    /// width (`TabDragGeometry.inlineRect`), and the gap opens at the slot edge nearest the card's leading edge, on the
    /// row as it shows with the gap in it. So the card never covers more than half of a tab beside its gap: a tab
    /// makes room when the card is half over it, as it does for a tab dragged inside its own strip
    /// (`TabReorderMath.insertionIndex`) and as the common browsers do, and a drop lands where the gap shows.
    ///
    /// The gap used to open at the edge nearest the POINTER, on the row without the gap (cx-6ggef, when the card was
    /// a preview that floated under the pointer). A card that stands in the row, held anywhere along its width, then
    /// stood beside its own gap: on the tab that had just made room for it, which stayed hidden while the hand rested.
    func resolvePhantom(at point: CGPoint, groupWidth: CGFloat?, grab: CGFloat = 0.5) -> TabGroupDropResolution {
        let pinnedCount = displayed.count(where: \.isPinned)
        let pointerX = convert(point, to: tabsClip).x
        if let groupWidth {
            let base = TabLayoutEngine.layout(items: baseLayoutItems(), availableWidth: viewportWidth, style: model.style, metrics: metrics)
            let entries = base.slots.filter { !$0.isPinned }
            let start = entries.first?.x ?? (base.contentWidth + (pinnedCount > 0 ? metrics.pinnedGroupGap : 0))
            let contentX = scrollMapping.contentX(pointerX, isPinned: false)
            let resolved = TabGroupDropMath.resolveGroup(entries: entries, start: start, draggedMinX: contentX - groupWidth / 2)
            return TabGroupDropResolution(index: pinnedCount + resolved.tabIndex, groupID: nil)
        }
        // The row as it shows with a gap in it: every tab at the width it has then. Where the gap stands changes no
        // width, so it is laid out at the row's end, and the edges a gap can open at are counted from the widths.
        var items = baseLayoutItems()
        items.insertPlaceholder(TabLayoutItem(id: Self.placeholderID, groupID: nil, fixedWidth: nil), atTabIndex: displayed.count)
        let shown = TabLayoutEngine.layout(items: items, availableWidth: viewportWidth, style: model.style, metrics: metrics)
        let gap = shown.slot(Self.placeholderID)
        let entries = shown.slots.filter { !$0.isPinned && $0.id != Self.placeholderID }
        let width = gap?.width ?? metrics.maxTabWidth
        // The card's leading edge: the pointer less the grab, kept inside the tabs' area as the card is.
        let area = tabsClip.bounds
        let leading = min(max(pointerX - min(max(grab, 0), 1) * width, area.minX), max(area.minX, area.maxX - width))
        let resolved = TabGroupDropMath.resolveTab(
            entries: entries,
            start: entries.first?.x ?? gap?.x ?? 0,
            draggedMinX: scrollMapping.contentX(leading, isPinned: false),
            currentGroup: dropPlaceholderGroup,
            hysteresis: width * Self.groupJoinHysteresis
        )
        return TabGroupDropResolution(index: pinnedCount + resolved.index, groupID: resolved.groupID)
    }
}
