import AppKit
import CmuxNextCompat
public import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextWakeups
import QuartzCore
// Layout, frame application (edge fades: `TabEdgeFade`), and the FrameScheduler animation client.
extension TabStripView {
    // MARK: - Layout

    func layoutItems() -> [TabLayoutItem] {
        var tabs = displayed
        if let drag, let from = tabs.firstIndex(where: { $0.id == drag.id }) {
            var item = tabs.remove(at: from)
            item.groupID = drag.targetGroup
            tabs.insert(item, at: min(max(drag.currentIndex, 0), tabs.count))
        }
        if let groupDrag = groups.drag {
            let members = tabs.filter { groupDrag.memberIDs.contains($0.id) }
            tabs.removeAll { groupDrag.memberIDs.contains($0.id) }
            tabs.insert(contentsOf: members, at: min(max(groupDrag.currentTabIndex, 0), tabs.count))
        }
        var items = TabGroupOrdering.layoutItems(tabs, groups: groups.byID, selectedID: model.selectedID, chipWidths: groups.chipWidths())
        if let index = dropPlaceholderIndex {
            let pinnedCount = tabs.count(where: \.isPinned)
            let placeholder = TabLayoutItem(id: Self.placeholderID, groupID: dropPlaceholderGroup, fixedWidth: groups.phantomWidth ?? groups.phantomTabWidth)
            items.insertPlaceholder(placeholder, atTabIndex: max(index, pinnedCount))
        }
        return items
    }

    /// `growsAdded` (default false): the `added` tabs open the Chrome way (`ui.animations.newTab` on,
    /// outside a gesture); otherwise they are there at once at full width (nx-cmdt-fix). `token` is the
    /// tween the tabs move on (open when tabs grow in, else this, else `tabMove`): Chrome moves every
    /// tab from where it is to its slot on one 200 ms ease-out, restarted only by a new target.
    /// `keepsSelectedInView`: the strip scrolls to the selected tab. `keepsClosing`: with no move, a closing tab still
    /// goes when its own move ends (its pane's width changed while it closed).
    func relayout(animated: Bool, added: Set<TabID> = [], growsAdded: Bool = false, token: MotionTween? = nil, keepsSelectedInView: Bool = false,
                  keepsClosing: Bool = false) {
        let grows = growsAdded
        rowPasses.layouts &+= 1
        // A selected new tab on a strip that still scrolls (held Cmd-T, a new tab during a reveal): that scroll ends
        // where it shows now, as a wheel takes one over (`settleScroll`), so the strip slides from there on this
        // change's one curve and neighbours stay edge to edge. Not beside a close: its frames are not written yet.
        // Where the tab that stands for that scroll shows as the scroll ends. Its stand runs on after it, so by this
        // change's begin it has crept off that place by what the lines between cost (more on a busy main thread).
        var stoodX: CGFloat?
        if grows, keepsSelectedInView, drag == nil, dying.isEmpty, scrollProbe.animationKeys()?.isEmpty == false {
            stoodX = standing.flatMap { cells[$0.id] }.map { TabStripMove.shownFrame($0.layer).minX }
            settleScroll()
            applyFrames()
        }
        result = TabLayoutEngine.layout(
            items: layoutItems(),
            availableWidth: viewportWidth,
            style: model.style,
            metrics: metrics,
            closingModeWidth: closingModeWidth,
            fullWidthTab: model.showsSelectedFullWidth ? model.selectedID : nil
        )
        // A new tab (Cmd-T, +, a script's tab) with `ui.animations.newTab` off is there at once, at its
        // slot and full width, and the tabs make room for it in the same frame. A drag or a torn-out
        // tab's drop keeps every move in flight as it was.
        let insertsAtOnce = !added.isEmpty && drag == nil && pendingDrop == nil && !grows
        // An opening tab's start is placed with the scroll as it was, so the scroll's change moves it as it moves its neighbours.
        let mappingBefore = scrollMapping, targets = TabStripTargets(self)
        let move = animated && !insertsAtOnce ? stripMove(grows ? .tabOpen : token ?? .tabMove) : nil
        // The previous tab's right edge as it is on screen now (Chrome StartInsertTabAnimation reads the
        // previous tab's current bounds): a new tab opens there and slides with it to its slot, so the
        // two move in lockstep on the same tween and never overlap (the proof's open overlap and the
        // cx-4t1tc hit test: a slot-based start sat under the still-shrinking previous tab).
        var previousMaxX: CGFloat?, previousPinned = false
        let dropped = pendingDrop?.id // read before the loop gives the drop its place
        var starts: [TabID: TabPlace] = [:]
        for slot in result.slots where slot.id != Self.placeholderID {
            defer { if grows { (previousMaxX, previousPinned) = (starts[slot.id]?.maxX ?? shownMaxX(slot.id, at: move?.begin) ?? slot.maxX, slot.isPinned) } }
            guard var place = placed[slot.id] else { continue }
            if added.contains(slot.id), move != nil {
                if let pendingDrop, pendingDrop.id == slot.id {
                    starts[slot.id] = TabPlace(x: pendingDrop.x, width: pendingDrop.width)
                } else if grows {
                    // Chrome (StartInsertTabAnimation): from the previous tab's current right edge minus
                    // the open width, that wide, no fade; the first tab starts at its slot. Chrome's 18 is
                    // its tab overlap (a tab 18 wide shows nothing); ours do not overlap, so the token
                    // is 0: the tab opens from nothing at the previous right edge (hq-4e 2026-10-15).
                    let open = metrics.chrome.openStartWidth
                    // A new first tab (index 0) opens at its slot from that width while the old first tab
                    // slides right; only a strip's very first tab is there at once (Chrome).
                    let alone = result.slots.count(where: { $0.id != Self.placeholderID }) == 1
                    // The first tab after the pinned ones opens past their gap, where its slot is (the close's
                    // mirror, `closingGap`): from the pinned tab's own edge it slid over the divider to its
                    // slot, that gap opening before it and closing after it while it grew.
                    let gap = previousPinned && !slot.isPinned ? metrics.pinnedGroupGap : 0
                    starts[slot.id] = previousMaxX.map { TabPlace(x: $0 + gap - open, width: open) }
                        ?? TabPlace(x: slot.x, width: alone ? slot.width : open)
                }
            }
            if pendingDrop?.id == slot.id, added.contains(slot.id) { pendingDrop = nil }
            // The dragged tab sits exactly under the pointer (`updateDrag`); a dragged group's members follow the block.
            if drag?.id != slot.id { place.x = groupDragX(for: slot) ?? slot.x }
            place.width = slot.width
            // Members of a collapsed group shrink into the chip and fade.
            place.alpha = slot.isCollapsed ? 0 : 1
            // Any other new tab or chip is at its place from its first frame.
            if added.contains(slot.id), move != nil, starts[slot.id] == nil { starts[slot.id] = place }
            placed[slot.id] = place
        }
        pinClosingTabs()
        updateCrowded()
        scrollOffset = TabScrollMath.clamp(scrollOffset, contentWidth: result.contentWidth, viewportWidth: viewportWidth)
        if keepsSelectedInView, drag == nil, let slot = model.selectedID.flatMap({ result.slot($0) }) {
            scrollOffset = TabScrollMath.offset(revealing: slot, current: scrollOffset, contentWidth: result.contentWidth, viewportWidth: viewportWidth,
                                                margin: metrics.scrollFadeWidth, leadingMargin: edgeFade.leadingMargin, fixedLeading: scrollMapping.band)
        }
        // On a strip that scrolls to show its selected new tab (Cmd-T, a reopened tab, a duplicate), the tab does not
        // grow from nothing on the previous tab's edge: there it was cut by the strip's end until the scroll was over.
        // It stands at its place on screen, whole, from its first frame, and the strip slides to it on the same tween;
        // what it covers meanwhile is masked under its pill (`TabOcclusion`). A strip that does not scroll: as before.
        let scrolled = scrollMapping.offset(isPinned: false) - mappingBefore.offset(isPinned: false)
        var slides: TabID?
        if let move, grows, keepsSelectedInView, abs(scrolled) > 0.5, let id = model.selectedID, id != dropped,
           starts[id] != nil || isOpening(id), let place = placed[id], cells[id]?.item.isPinned == false {
            starts[id] = TabPlace(x: place.x - scrolled, width: place.width)
            // The tab that stood there for the scroll before this one (held Cmd-T) joins the slide under the new
            // tab's pill: on the edge of the tab before it, which was still sliding out from under it, at its slot's
            // width, masked by the side it is drawn on (`standingSides`). (Started no wider than the pill hid, it was
            // still short at the next key: narrow, its title cut, clear of the pill.) Its stand ends here: the part that
            // held it against the earlier scroll goes, and that scroll's part stays on it as on the tab before it, so the
            // two keep one edge while both slides run. (Left standing, it lay over that tab by what the earlier slide owed.)
            if let stood = standing, stood.id != id, starts[stood.id] == nil,
               let cell = cells[stood.id], cell.layer.animation(forKey: stood.key) != nil, let rest = placed[stood.id],
               abs((stoodX ?? TabStripMove.shownFrame(cell.layer, at: move.begin).minX) - scrollMapping.viewX(place.x, isPinned: false)) < 1,
               let at = result.slots.firstIndex(where: { $0.id == stood.id }) {
                let before = at > 0 ? result.slots[at - 1].id : nil
                let edge = before.flatMap { before in cells[before]?.layer ?? before.chipGroupID.flatMap { groups.chips[$0]?.layer } }
                    .map { mappingBefore.contentX(TabStripMove.shownFrame($0, at: move.begin).maxX, isPinned: false) } ?? rest.x
                TabStripMove.cancel(cell.layer, keepsScroll: true)
                let slid = mappingBefore.contentX(TabStripMove.shownFrame(cell.layer, at: move.begin).minX, isPinned: false) - rest.x
                starts[stood.id] = TabPlace(x: edge - slid, width: rest.width)
                slides = stood.id
            }
            standing = (id, "\(TabStripMove.keyPrefix)\(move.generation).position")
        }
        // No motion (not animated, a tab there at once, a window with no screen): a closing tab's room is
        // already given away, so it goes now too, one consistent frame.
        if move == nil, !keepsClosing { for id in dying { removeTab(id) } }
        TabSeparatorVisibility.apply(to: self)
        // An opening tab first shows where it opens from; the move takes it to its slot.
        if !starts.isEmpty { place(starts, mapping: mappingBefore, slides: slides) }
        applyFrames(move: move?.joining(!starts.isEmpty || token == .tabClose || targets.changed(in: self)), scrollFrom: mappingBefore)
        noteNaturalWidth()
    }

    /// ``isCrowded`` from the layout just made. Closing mode's pretend width keeps the tabs as they
    /// were, so a close in progress does not flip it.
    func updateCrowded() {
        let squeezed = model.style != .compact && result.standardWidth > 0 && result.standardWidth < metrics.maxTabWidth - 0.5
        let crowded = closingModeWidth == nil ? result.isOverflowing || squeezed : isCrowded
        guard crowded != isCrowded else { return }
        isCrowded = crowded
        reveal.hover.restAlpha = TabTunables.restingControlAlpha(crowded: crowded, minimal: DesignSettings.shared.sidebarSections.hidesControlsUntilHover)
        onCrowdedChange?(crowded)
    }

    /// A closing tab's left edge stays on the previous tab's right edge minus the close width (0: our
    /// tabs do not overlap) while it shrinks to that width (Chrome StartRemoveTabAnimation), following
    /// that tab as it resizes: both move on one tween from one frame. The previous tab is the nearest one
    /// left of it that stayed when it closed (`closingAnchor(of:staying:)`; by order, not by x: a tab
    /// opened meanwhile must not move it a slot); the first tab keeps its x. An anchor that closes too is pinned first, so the order of `dying` never
    /// changes where a tab rests.
    func pinClosingTabs() {
        var pinned: Set<TabID> = []
        for id in dying where id.chipGroupID == nil { pinClosingTab(id, pinned: &pinned) }
    }

    private func pinClosingTab(_ id: TabID, pinned: inout Set<TabID>) {
        guard pinned.insert(id).inserted, var place = placed[id] else { return }
        let previousMaxX: CGFloat?
        if let anchor = closingAnchors[id] {
            // The left neighbour's slot, or its own closing geometry (pinned first) when it is closing too.
            if let anchor, anchor.chipGroupID == nil, dying.contains(anchor) { pinClosingTab(anchor, pinned: &pinned) }
            previousMaxX = anchor.flatMap { a in result.slot(a).map { $0.maxX + closingGap(after: $0, of: id) } ?? placed[a]?.maxX }
        } else {
            previousMaxX = result.slots.last { $0.id != Self.placeholderID && $0.x < place.x - 0.5 }?.maxX
        }
        place.x = previousMaxX.map { $0 - metrics.chrome.closeEndWidth } ?? place.x
        placed[id] = place
    }

    /// The motion of a strip change on `token`, or nil when it applies at once (the token does not
    /// animate, or the window has no screen, where Core Animation would never end it).
    func stripMove(_ token: MotionTween) -> TabStripMove? {
        guard let motion = MotionMove.tween(token, in: Motion.tabs, window: window), Motion.canAnimate(in: self) else { return nil }
        moveGeneration += 1
        return TabStripMove(generation: moveGeneration, motion: motion, closing: token == .tabClose ? nil : MotionMove.tween(.tabClose, in: Motion.tabs, window: window))
    }

    /// Runs `work` once no strip move is in flight (at once when none is): a tab's open has ended its motion.
    public func whenStill(_ work: @escaping @MainActor () -> Void) {
        guard !movesInFlight.isEmpty else { return work() }
        stillWaiters.append(work)
    }

    /// Every move of `generation` ended: a closing tab or chip it carried goes, and the masks and
    /// clips that only that motion needed come off.
    func moveEnded(_ generation: Int) {
        movesInFlight.remove(generation)
        if movesInFlight.isEmpty, !stillWaiters.isEmpty {
            let waiting = stillWaiters
            stillWaiters.removeAll()
            waiting.forEach { $0() }
        }
        let now = CACurrentMediaTime()
        // The move that ends last carries it; a little slack for the completion's own frame.
        for id in dying where (goesAt[id] ?? .infinity) <= now + 0.02 { removeTab(id) }
        // A tab's parts at rest again: placed, the parts they no longer need removed.
        for cell in cells.values where (cell.innerPath?.end ?? .infinity) <= now + 0.02 { cell.layoutLayers() }
        // Masks whose path ended come off (or stay, exact, for what still moves).
        if occlusionEnds.values.contains(where: { $0 <= now + 0.02 }) { updateOcclusion(settle: 0.02) }
        if movesInFlight.isEmpty { reportCornerLead() }
    }

    /// Masks the tabs the selected pill covers now and along every move in flight (`TabOcclusion`).
    /// `settle`: a path that ends within it counts as ended.
    func updateOcclusion(settle: CFTimeInterval = 0.001) {
        rowPasses.occlusion &+= 1
        let selected = model.selectedID.flatMap { dying.contains($0) ? nil : $0 }
        occlusionEnds = TabOcclusion.update(cells: cells, selected: selected, band: scrollMapping.band, settle: settle, leads: standingSides(selected))
    }

    /// `result` by tab, built once per layout.
    var slotIndex: TabSlotIndex {
        if let slotIndexCache { return slotIndexCache }
        let index = TabSlotIndex(result)
        slotIndexCache = index
        return index
    }

    func reveal(_ id: TabID, animated: Bool) {
        guard let slot = slotIndex.slots[id] else { return }
        let target = TabScrollMath.offset(
            revealing: slot,
            current: scrollOffset,
            contentWidth: result.contentWidth,
            viewportWidth: viewportWidth,
            margin: metrics.scrollFadeWidth, leadingMargin: edgeFade.leadingMargin,
            fixedLeading: scrollMapping.band
        )
        // Already in view (a switch between shown tabs): the strip does not move.
        guard target != scrollOffset else { return }
        let from = scrollMapping
        scrollOffset = target
        var move: TabStripMove?
        if animated, !reduceMotion, Motion.canAnimate(in: self), let motion = MotionMove.spring(.scroll, in: Motion.tabs, window: window) {
            moveGeneration += 1
            move = TabStripMove(generation: moveGeneration, motion: motion, closing: nil, isScroll: true)
        }
        applyFrames(move: move, scrollFrom: from)
    }

    /// A wheel or a drag's autoscroll takes the scroll over: the scroll part of every move still in
    /// flight (a reveal's spring, a relayout that keeps the selected tab in view) ends where it shows
    /// now (the scroll offset becomes that), so nothing drifts against the gesture; the rest of a
    /// relayout (tabs making room, a close) keeps moving.
    func settleScroll() {
        guard scrollProbe.animationKeys()?.isEmpty == false else { return }
        // What the scroll parts add now (a view x is the content x minus the offset): the probe takes only them.
        let shown = MotionPath(scrollProbe, "position").value(at: CACurrentMediaTime()).x
        scrollOffset = TabScrollMath.clamp(scrollOffset - (shown - scrollProbe.position.x), contentWidth: result.contentWidth,
                                           viewportWidth: viewportWidth)
        var layers = [scrollProbe] + cells.values.map(\.layer) + groups.chips.values.map(\.layer)
        layers += groups.bands.values.flatMap { [$0.washLayer, $0.lineLayer] }
        layers += [newTabButton.layer, newTabMenuButton.layer].compactMap { $0 } + [pinnedDivider]
        TabStripMove.cancelScroll(on: layers)
    }

    /// A closing tab or chip in `move` (`moved`: it animated in it) goes when its last move ends; one
    /// the change did not move goes when this change ends.
    func noteClosing(_ id: TabID, moved: Bool, move: TabStripMove) {
        guard dying.contains(id) else { return }
        // A reveal's spring only scrolls it (it may be cut short by a wheel): the close decides when it goes.
        let end = CACurrentMediaTime() + (moved && !move.isScroll ? move.duration(closing: id.chipGroupID == nil) : 0)
        goesAt[id] = max(goesAt[id] ?? 0, end)
    }

    /// Where `id`'s cell shows at media time `time` (nil: now), its right edge in content coordinates, with every
    /// move in flight (`TabStripMove.shownFrame`, also those added since the last commit); nil when it has no cell.
    func shownMaxX(_ id: TabID, at time: CFTimeInterval? = nil) -> CGFloat? {
        guard let layer = cells[id]?.layer ?? id.chipGroupID.flatMap({ groups.chips[$0]?.layer }) else { return nil }
        let frame = TabStripMove.shownFrame(layer, at: time ?? CACurrentMediaTime())
        return scrollMapping.contentX(frame.maxX, isPinned: cells[id]?.item.isPinned ?? false)
    }

    /// Where `id`'s cell shows now, its left edge in content coordinates.
    func shownX(_ id: TabID) -> CGFloat? {
        guard let cell = cells[id] else { return nil }
        return scrollMapping.contentX(TabStripMove.shownFrame(cell.layer).minX, isPinned: cell.item.isPinned)
    }

    /// The strip's scroll mapping now: pinned tabs fixed, unpinned tabs at the scroll's current value.
    var scrollMapping: TabScrollMapping { scrollMapping(offset: scrollOffset) }

    /// The scroll mapping of the current layout at `offset` (the target, for settled geometry).
    func scrollMapping(offset: CGFloat) -> TabScrollMapping {
        TabScrollMapping(result: result, viewportWidth: viewportWidth, minimumScrollable: metrics.minActiveTabWidth, offset: offset)
    }

    /// The layer a tab's cell draws in: `tabsClip`'s for a pinned tab, else the clipped scrolling layer.
    func tabsLayer(isPinned: Bool) -> CALayer? {
        isPinned ? tabsClip.layer : scrollingLayer
    }

    /// The cell's frame in its layer for `place` at the current scroll.
    func cellFrame(_ place: TabPlace, isPinned: Bool) -> CGRect { cellFrame(place, isPinned: isPinned, mapping: scrollMapping) }

    /// The cell's frame in its layer for `place` at `mapping`'s scroll.
    func cellFrame(_ place: TabPlace, isPinned: Bool, mapping: TabScrollMapping) -> CGRect {
        let scale = window?.backingScaleFactor ?? 2
        func pixel(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        let minX = pixel(mapping.viewX(place.x, isPinned: isPinned))
        let maxX = pixel(mapping.viewX(place.x + max(0, place.width), isPinned: isPinned))
        return CGRect(x: minX, y: tabTop, width: maxX - minX, height: min(metrics.tabHeight, bounds.height))
    }

    /// Shows the cells and chips of `places` there at once, at `mapping`'s scroll (where a new tab
    /// opens from, or a new chip first shows); `placed` is unchanged.
    func place(_ places: [TabID: TabPlace], mapping: TabScrollMapping, slides: TabID? = nil) {
        framedCells = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (id, place) in places {
            if let cell = cells[id] {
                // A tab dropped back may still carry its lift's moves. `slides` keeps the scroll part it shares with its neighbours.
                TabStripMove.cancel(cell.layer, keepsScroll: id == slides)
                cell.frame = cellFrame(place, isPinned: cell.item.isPinned, mapping: mapping)
                // Its parts end the path they followed (a resize already laid them out at rest).
                if cell.innerPath != nil { cell.layoutLayers() }
            } else if let group = id.chipGroupID, let chip = groups.chips[group] {
                chip.frame = cellFrame(place, isPinned: false, mapping: mapping)
            }
        }
        CATransaction.commit()
    }

    /// Writes every cell, chip, band and the + at its place now. With `move`, each layer the change moved
    /// animates there from where it was (render server, no per-frame work here); without, it is there at
    /// once while any move in flight keeps running on top (a scroll, a resize). The dragged tab and a
    /// dragged group never animate: they sit exactly under the pointer.
    /// `scrollFrom`: the mapping the layers showed before (its offset); with `move`, the scroll's share
    /// of each move runs under its own key (`TabStripMove.addScroll`), so a wheel ends it alone.
    func applyFrames(move: TabStripMove? = nil, scrollFrom: TabScrollMapping? = nil) {
        rowPasses.frames &+= 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let move {
            let generation = move.generation
            moveClock.began(move, in: self)
            CATransaction.setMainCompletion { [weak self] in self?.moveEnded(generation) }
        }
        defer { CATransaction.commit() }
        let tabHeight = min(metrics.tabHeight, bounds.height)
        let tabY = tabTop
        let mapping = scrollMapping
        let offset = mapping.offset(isPinned: false)
        let scale = window?.backingScaleFactor ?? 2
        func pixel(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        // The scrolling layer starts after the pinned band, with tabsClip's coordinates inside.
        let clip = tabsClip.bounds
        scrollingLayer.frame = CGRect(x: mapping.band, y: clip.minY, width: max(0, clip.width - mapping.band), height: clip.height)
        scrollingLayer.bounds.origin = CGPoint(x: mapping.band, y: clip.minY)
        // The view x the scroll alone moved a layer of each region by (shown before minus now).
        func scrollPart(isPinned: Bool) -> CGFloat {
            guard let scrollFrom else { return 0 }
            return mapping.offset(isPinned: isPinned) - scrollFrom.offset(isPinned: isPinned)
        }
        if let move, abs(scrollPart(isPinned: false)) > 0.01 {
            if scrollProbe.superlayer == nil { tabsClip.layer?.addSublayer(scrollProbe) }
            move.addScroll(scrollPart(isPinned: false), to: scrollProbe)
        }
        var trailing: CGFloat = 0
        for (id, cell) in cells {
            guard let place = placed[id] else { continue }
            let isPinned = cell.item.isPinned
            // A tab pinned or unpinned since it was made moves to its region's layer.
            if let parent = tabsLayer(isPinned: isPinned), cell.layer.superlayer !== parent { parent.addSublayer(cell.layer) }
            let frame = cellFrame(place, isPinned: isPinned)
            let opacity = Float(min(max(place.alpha, 0), 1))
            var moved = false
            // A tab still moving from an earlier change joins one that moves a target: it restarts from where it shows on
            // this change's curve, so every tab of the strip moves on one curve and neighbours stay edge to edge.
            let restarts = move?.restarts(cell.layer) ?? false
            // A tab the scroll alone moves keeps its place on screen: its scroll part and the rest cancel.
            if let move, restarts || frame != cell.frame || opacity != cell.layer.opacity || abs(scrollPart(isPinned: isPinned)) > 0.01 {
                // The root moves; its parts follow its width path (`TabCell.retimeInner`), its mask the pill's (`TabOcclusion`).
                let before = TabStripMove.snapshot(cell.layer, depth: 0, masks: false)
                let resized = frame.size != cell.frame.size
                cell.setFrame(frame, laysOut: false)
                cell.layer.opacity = opacity
                moved = move.animate(from: before, closing: dying.contains(id), scroll: scrollPart(isPinned: isPinned), restarts: restarts)
                // A new width path (a resize, or a restart that replaced the one in flight): the parts follow it.
                if resized || restarts { cell.layoutLayers() }
            } else {
                cell.frame = frame
                cell.layer.opacity = opacity
            }
            // The dragged tab and a dragged group's members sit exactly under the pointer (their width still moves).
            if drag?.id == id || groups.isDragged(id) { TabStripMove.cancelPosition(cell.layer) }
            if let move { noteClosing(id, moved: moved, move: move) }
            cell.accessibility.setAccessibilityFrameInParentSpace(tabsClip.convert(cell.frame, to: self))
            // The lifted tab can slide past the last slot (`dragTrailingLimit`): the + stays after the slots.
            let liftedSlotEnd = drag?.id == id ? result.slot(id).map(\.maxX) : nil
            trailing = max(trailing, liftedSlotEnd ?? place.maxX)
        }
        updateCornerFlush(tabY: tabY, tabHeight: tabHeight)
        updateOcclusion()
        layoutPinnedDivider(mapping: mapping, tabY: tabY, tabHeight: tabHeight, pixel: pixel, move: move, scroll: scrollPart(isPinned: true))
        for group in groups.chips.keys {
            guard let place = placed[.groupChip(group)] else { continue }
            trailing = max(trailing, place.maxX)
        }
        applyGroupFrames(offset: offset, tabY: tabY, tabHeight: tabHeight, pixel: pixel, move: move, scroll: scrollPart(isPinned: false))
        framedCells = FramedCells(basis: cellFrameBasis(mapping: mapping), trailing: trailing, count: cells.count)
        let buttonWidth = metrics.newTabButtonWidth
        let buttonX = tabsClip.frame.minX + min(trailing - offset, viewportWidth) + newTabLeadingGap
        // A tab's height in every look (`Metrics.tabBarControlSide`), the pane ⋮'s too, centered on the tabs.
        let buttonHeight = NewTabButtonView.frameHeight
        let buttonFrame = CGRect(x: pixel(buttonX), y: pixel(tabY + (tabHeight - buttonHeight) / 2), width: buttonWidth, height: buttonHeight)
        let buttonFrom = newTabButton.frame.origin
        newTabButton.frame = buttonFrame
        newTabMenuButton.frame = CGRect(x: buttonFrame.maxX, y: buttonFrame.minY,
                                       width: newTabControlsWidth - buttonWidth, height: buttonFrame.height)
        // The scroll moves it only where it follows the last tab both before and now (not held at the strip's end).
        let buttonEnd = pixel(tabsClip.frame.minX + viewportWidth) - 0.5
        let scroll = buttonFrame.minX < buttonEnd && buttonFrom.x < buttonEnd ? scrollPart(isPinned: false) : 0
        let buttonLayers = [newTabButton.layer, newTabMenuButton.layer].compactMap { $0 }
        let buttonRestarts = move.map { move in buttonLayers.contains { move.restarts($0) } } ?? false
        if let move, buttonRestarts || buttonFrom != buttonFrame.origin || abs(scroll) > 0.01 {
            // Both controls follow the same move and scroll, staying adjacent throughout the transition; one still
            // moving restarts from where it shows on this change's curve, with the tabs.
            let delta = CGPoint(x: buttonFrom.x - buttonFrame.minX - scroll, y: buttonFrom.y - buttonFrame.minY)
            for layer in buttonLayers {
                move.move(layer, position: delta, as: "button")
                move.addScroll(scroll, to: layer)
            }
        }
        edgeFade.update()
        // Tabs moved (scroll, reflow, close): what is under a still pointer may differ. Hit testing reads
        // the targets, the frames written above.
        geometryDidChange()
        // A drag, a group drag or a torn-out tab over the strip autoscrolls at an edge; `debug.motion`
        // samples a move's travel while it records.
        if drag != nil || groups.drag != nil || phantomPoint != nil || ConnectedSheetDragMotion.isTracking(self) || (move != nil && MotionTrace.isEnabled) { startAnimating() }
    }

    // MARK: - Drag autoscroll

    /// Runs drag autoscroll on the window's one `MotionClock`, and `debug.motion`'s travel samples while
    /// it records. Nothing else in the strip steps per frame.
    func startAnimating() {
        guard window != nil else { return }
        let clock = MotionClock.forView(self)
        if let motionClock, motionClock !== clock { motionClock.stop(self) }
        motionClock = clock
        clock.run(self, trace: "tabs.autoscroll")
    }
}

extension TabStripView: MotionAnimating {
    /// Autoscroll has no end state: out of sight it just stops.
    public func motionSettle() {}

    /// One autoscroll frame; false when no drag sits in an edge fade and no recorded move travels.
    public func motionStep(_ dt: Double) -> Bool {
        let scrolling = autoscrollDuringDrag(CGFloat(dt)) || ConnectedSheetDragMotion.step(self)
        guard MotionTrace.isEnabled else { return scrolling }
        // `debug.motion` (motion proofs): the points the strip's moves have left to travel (x and width),
        // read off the presentation layers; reading them changes nothing that draws.
        let travel = cells.values.reduce(0.0) { sum, cell in
            guard let shown = cell.layer.presentation() else { return sum }
            return sum + Double(abs(shown.frame.minX - cell.frame.minX) + abs(shown.frame.width - cell.frame.width))
        }
        MotionTrace.sample("tabs.travel", travel)
        return scrolling || travel > 0.25
    }
}
