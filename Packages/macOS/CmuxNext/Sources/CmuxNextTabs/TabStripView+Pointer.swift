public import AppKit
public import CmuxNextDesign
import QuartzCore
// Hit testing, hover, clicks, context menu, and wheel scrolling.
extension TabStripView {
    // MARK: - Hit testing

    /// `shown`: the tab drawn under `point` now, where a strip move in flight shows it (hover and its card: what a still
    /// pointer is over while the tabs slide under it); else the tab whose resting place is there (a click).
    func tabID(at point: CGPoint, shown: Bool = false) -> TabID? {
        let local = convert(point, to: tabsClip)
        guard local.x >= 0, local.x <= tabsClip.bounds.width else { return nil }
        // An unpinned tab scrolled under the fixed pinned band is hidden there: only pinned tabs hit.
        let showsUnpinned = scrollMapping.showsUnpinned(at: local.x)
        let now = CACurrentMediaTime()
        for item in displayed where item.isPinned || showsUnpinned {
            guard let cell = cells[item.id] else { continue }
            let frame = shown ? hoverFrame(cell, at: now) : cell.frame
            guard frame.width > 0.5 else { continue }
            // The full strip height is the hit area, not just the tab body.
            if local.x >= frame.minX, local.x < frame.maxX, local.y >= 0, local.y <= tabsClip.bounds.height {
                return item.id
            }
        }
        return nil
    }

    func isInCloseButton(_ id: TabID, _ point: CGPoint, shown: Bool = false) -> Bool {
        guard let cell = cells[id], let rect = cell.closeButtonRect else { return false }
        let local = convert(point, to: tabsClip)
        let frame = shown ? hoverFrame(cell, at: CACurrentMediaTime()) : cell.frame
        let inCell = CGPoint(x: local.x - frame.minX, y: local.y - frame.minY)
        return cell.metrics.closeHitRect(rect).contains(inCell)
    }

    /// Whether `point` (strip coordinates) is on tab `id`'s speaker, with a
    /// little slack around the small glyph.
    func isInAudioButton(_ id: TabID, _ point: CGPoint, shown: Bool = false) -> Bool {
        // The close button wins where the slack reaches it.
        guard let cell = cells[id], let rect = cell.audioButtonRect, !isInCloseButton(id, point, shown: shown) else { return false }
        let local = convert(point, to: tabsClip)
        let frame = shown ? hoverFrame(cell, at: CACurrentMediaTime()) : cell.frame
        let inCell = CGPoint(x: local.x - frame.minX, y: local.y - frame.minY)
        return rect.insetBy(dx: -3, dy: -4).contains(inCell)
    }

    /// `cell`'s frame as drawn at media time `time`: its resting frame plus every strip move in flight on it (the
    /// resting frame alone, with no work, when none is).
    func hoverFrame(_ cell: TabCell, at time: CFTimeInterval) -> CGRect {
        guard cell.layer.animationKeys()?.contains(where: { $0.hasPrefix(TabStripMove.keyPrefix) }) == true else { return cell.frame }
        return TabStripMove.shownFrame(cell.layer, at: time)
    }

    func isInNewTabButton(_ point: CGPoint) -> Bool {
        !newTabButton.isHidden && newTabButton.frame.contains(convert(point, to: contentView))
    }

    func isInNewTabMenuButton(_ point: CGPoint) -> Bool {
        !newTabMenuButton.isHidden && newTabMenuButton.frame.contains(convert(point, to: contentView))
    }

    // MARK: - Hover

    func setHovered(_ id: TabID?) {
        guard id != hoveredID else { return }
        if let hoveredID { cells[hoveredID]?.isHovered = false }
        hoveredID = id
        if let id { cells[id]?.isHovered = true }
        onHoverTab?(id)
        goo?.hover(id, in: self)
    }

    /// `moved`: a pointer event (true) or content that moved under a still pointer (false, `geometryDidChange`).
    func updateHover(at point: CGPoint, moved: Bool) {
        // No hover (or hover card) while any drag involves this strip.
        let dragging = drag != nil || detachedID != nil || dropPlaceholderIndex != nil
            || groups.drag != nil || groups.detachedGroupID != nil
        let chip = dragging ? nil : chipGroup(at: point)
        // The tab drawn under the pointer: an open, close or scroll slides the tabs under a still pointer, and the
        // highlight stays on the tab it is over, never jumping to the one whose resting place is there while that one
        // is still a slot away (ask-3fda3b3a7e: the highlight stepped about 45 pt right on Cmd-T, then slid back).
        let id = dragging || chip != nil ? nil : tabID(at: point, shown: true)
        setHovered(id)
        setHoveredChip(chip)
        let closeID = id.flatMap { isInCloseButton($0, point, shown: true) ? $0 : nil }
        if closeID != closeHoveredID {
            if let closeHoveredID { cells[closeHoveredID]?.isCloseHovered = false }
            closeHoveredID = closeID
            if let closeID { cells[closeID]?.isCloseHovered = true }
        }
        setAudioHovered(id.flatMap { isInAudioButton($0, point, shown: true) ? $0 : nil })
        newTabButton.isHovered = !dragging && isInNewTabButton(point)

        // The coordinator hit-tests the pointer itself (`TabHoverCardController.target`).
        if moved, let window { hoverCards.pointerMoved(to: window.convertPoint(toScreen: convert(point, to: nil))) }
    }

    /// The speaker under the pointer: its fill, and a tooltip naming what a click does.
    func setAudioHovered(_ id: TabID?) {
        if id != audioHoveredID {
            if let audioHoveredID { cells[audioHoveredID]?.isAudioHovered = false }
            audioHoveredID = id
            if let id { cells[id]?.isAudioHovered = true }
        }
        let tip = id.flatMap { cells[$0]?.item.audio }.map { $0 == .muted ? Strings.unmuteTab : Strings.muteTab }
        // tooltip-native-allow: the strip's speakers are layers, not views; a themed tracker added while the
        // pointer is already inside gets no mouseEntered, and one anchors below the whole strip.
        if toolTip != tip { toolTip = tip }
    }

    /// Shows tab `id`'s hover card now (with its CPU and memory) until the
    /// next key press, click or scroll. False when the tab has no visible
    /// cell or the window is hidden.
    @discardableResult
    public func showHoverCard(for id: TabID) -> Bool {
        guard model.tab(id) != nil, let cell = cells[id], cell.frame.width > 0.5, let window else { return false }
        let target = HoverTarget(id: TabHoverCardController.targetID(id), window: window.windowNumber,
                                 delay: hoverCard.delay, leave: hoverCard.leave)
        hoverCards.pin(target, from: hoverCard)
        return hoverCards.isShowing(target.id)
    }

    public override func mouseEntered(with event: NSEvent) {
        if closingWatch.trackingEvent(event, entered: true) { return }
        pointerEntered(at: event.locationInWindow)
    }

    public override func mouseMoved(with event: NSEvent) {
        buttonReveal.pointerInStrip = true
        updateHover(at: convert(event.locationInWindow, from: nil), moved: true)
    }

    public override func mouseExited(with event: NSEvent) {
        if closingWatch.trackingEvent(event, entered: false) { return }
        pointerExited(at: event.locationInWindow)
    }

    /// An exit, or the strip moved away under a still pointer (`geometryDidChange`).
    func pointerLeft() {
        buttonReveal.pointerInStrip = false
        clearHover()
        newTabButton.isHovered = false
        // Deferred relayout: tabs resize once the pointer has left the extended strip for the delay.
        if closingModeWidth != nil { closingWatch.pointerLeft() }
    }

    // MARK: - Clicks

    public override func mouseDown(with event: NSEvent) {
        newTabMenuPressHeld = false // a menu a subview's press opened sent the strip no release
        hoverCards.dismiss(.action)
        let point = convert(event.locationInWindow, from: nil)
        // A press before the strip's model sync (right after a close) catches up first.
        if model.orderedTabs.map(\.id) != lastModelOrder { sync(fromModel: true) }
        // Titlebar space (the gaps between pills too, #48653): the window moved or ran its double-click action.
        if pressIsTitlebar(at: point) { return }
        if isInNewTabMenuButton(point) {
            showNewTabMenu(anchor: newTabMenuButton)
            return
        }
        if !isInNewTabButton(point), let id = arrivingCloseTab(at: point) {
            pressedCloseID = id
            cells[id]?.isClosePressed = true
            return
        }
        if isInNewTabButton(point) {
            if opensNewTabMenuOnPress, !event.modifierFlags.contains(.option) {
                showNewTabMenu()
                return
            }
            pressedNewTab = true
            newTabButton.isPressed = true
            newTabHold.start()
            return
        }
        if let group = chipGroup(at: point) {
            groups.press = TabStripGroupState.Press(groupID: group, start: point)
            groups.chips[group]?.isPressed = true
            startChipHold(group)
            return
        }
        if let id = tabID(at: point) {
            if isInCloseButton(id, point) {
                pressedCloseID = id
                cells[id]?.isClosePressed = true
                return
            }
            // The speaker is a button: the press neither selects nor drags the
            // tab, and the release on it mutes or unmutes (Chrome).
            if isInAudioButton(id, point) {
                pressedAudioID = id
                cells[id]?.isAudioPressed = true
                return
            }
            // The first click selected the tab; the second renames it (the screen bar) or zooms its pane.
            if event.clickCount == 2, Self.selectionClick(event.modifierFlags) == .plain {
                if renamesOnDoubleClick { beginInlineRename(id) } else { model.send(.toggleZoom(id)) }
                return
            }
            // Select on mouse down; Cmd and Shift add to the selection (`selectOnPress`).
            press = TabStripPress(id: id, start: point)
            selectOnPress(id, modifiers: event.modifierFlags)
            return
        }
        // Empty strip space does nothing here: only the + button opens a tab
        // (Leo 2026-10-12). In the window's top row it is the titlebar, which
        // the window already moved or ran its double-click action for
        // (`TitlebarDragPolicy`).
    }

    public override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if newTabMenuPressHeld { return trackNewTabMenuPress(event) }
        if let id = pressedCloseID {
            cells[id]?.isClosePressed = isInCloseButton(id, point) || arrivingCloseTab(at: point) == id
            return
        }
        if pressedNewTab {
            let inside = isInNewTabButton(point)
            newTabButton.isPressed = inside
            if !inside {
                // Leaving + cancels the hold. A later release inside still
                // performs the ordinary click, without restarting the timer.
                _ = newTabHold.end()
            }
            return
        }
        if let id = pressedAudioID {
            cells[id]?.isAudioPressed = isInAudioButton(id, point)
            return
        }
        if drag != nil {
            updateDrag(at: point, event: event)
            return
        }
        if groups.drag != nil {
            updateGroupDrag(at: point, event: event)
            return
        }
        if let press = groups.press, !press.openedEditor, hypot(point.x - press.start.x, point.y - press.start.y) > TabTunables.dragStartDistance.value {
            beginGroupDrag(press)
            updateGroupDrag(at: point, event: event)
            return
        }
        if let press, hypot(point.x - press.start.x, point.y - press.start.y) > TabTunables.dragStartDistance.value {
            beginDrag(press)
            updateDrag(at: point, event: event)
        }
    }

    public override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if newTabMenuPressHeld {
            newTabMenuPressHeld = false
            trackNewTabMenuPress(event)
            endNewTabPress(at: point)
            return
        }
        if let id = pressedCloseID {
            pressedCloseID = nil
            cells[id]?.isClosePressed = false
            if isInCloseButton(id, point) || arrivingCloseTab(at: point) == id { close(id, source: .mouse, at: point) }
            return
        }
        if let id = pressedAudioID {
            pressedAudioID = nil
            cells[id]?.isAudioPressed = false
            if isInAudioButton(id, point) { model.send(.toggleAudioMute(id)) }
            updateHover(at: point, moved: false)
            return
        }
        if endNewTabPress(at: point, modifiers: event.modifierFlags) { return }
        if drag != nil { endDrag() }
        if press?.collapsesSelection == true { model.clearMultiSelection() }
        press = nil
        if groups.drag != nil {
            endGroupDrag()
        } else if let press = groups.press {
            groups.chips[press.groupID]?.isPressed = false
            if !press.openedEditor, chipGroup(at: point) == press.groupID {
                model.send(.toggleGroupCollapsed(press.groupID))
            }
        }
        groups.press = nil
        groups.holdTask?.cancel()
        // A click is not a pointer move: the card stays dismissed (quiet).
        updateHover(at: point, moved: false)
    }

    public override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return super.otherMouseDown(with: event) }
        hoverCards.dismiss(.action)
        middlePressID = tabID(at: convert(event.locationInWindow, from: nil))
    }

    public override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return super.otherMouseUp(with: event) }
        let id = tabID(at: convert(event.locationInWindow, from: nil))
        if let id, id == middlePressID { close(id, source: .middleClick) }
        middlePressID = nil
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        let menu = contextMenu(for: event)
        if let menu { menuTracking.begin(menu) }
        return NSMenu.withoutSystemItems(menu)
    }

    private func contextMenu(for event: NSEvent) -> NSMenu? {
        hoverCards.dismiss(.action)
        let point = convert(event.locationInWindow, from: nil)
        // A right click keeps the native menu: only left-click menus are glass (Lawrence, 2026-12-08).
        if isInNewTabMenuButton(point) {
            showNewTabMenu(anchor: newTabMenuButton, native: true)
            return nil
        }
        if isInNewTabButton(point) {
            // Anchored under the button, like the press-and-hold menu.
            showNewTabMenu(native: true)
            return nil
        }
        if let group = chipGroup(at: point) {
            // The group editor bubble, as Chrome's (Lawrence 2026-10-14); Option-right-click keeps the full menu.
            if event.modifierFlags.contains(.option), let menu = contextMenuProvider?(.group(group)) { return menu }
            showGroupEditor(for: group)
            return nil
        }
        if let id = tabID(at: point) {
            return contextMenuProvider?(.tab(id, selection: model.contextSelection(for: id)))
        }
        return contextMenuProvider?(.emptyStrip)
    }

    public override func scrollWheel(with event: NSEvent) {
        guard result.isOverflowing else { return super.scrollWheel(with: event) }
        var delta = event.scrollingDeltaX
        // Vertical wheels scroll the strip too.
        if abs(event.scrollingDeltaY) > abs(delta) { delta = event.scrollingDeltaY }
        if !event.hasPreciseScrollingDeltas { delta *= 12 }
        settleScroll()
        let next = TabScrollMath.clamp(scrollOffset - delta, contentWidth: result.contentWidth, viewportWidth: viewportWidth)
        guard next != scrollOffset else { return }
        scrollOffset = next
        hoverCards.dismiss(.action)
        applyFrames()
    }

    /// Mouse-up after a press on +. Returns whether the press was on +.
    /// A click opens a tab at once; a hold already showed the menu
    /// and must not also open a tab.
    @discardableResult
    func endNewTabPress(at point: CGPoint, modifiers: NSEvent.ModifierFlags = []) -> Bool {
        let holdOpenedMenu = newTabHold.end()
        guard pressedNewTab else { return holdOpenedMenu }
        pressedNewTab = false
        newTabButton.isPressed = false
        if !holdOpenedMenu, isInNewTabButton(point) { model.send(.newTab(after: nil, sameKind: modifiers.contains(.option))) }
        return true
    }

    /// One menu builder for the adjacent chooser, hold/right-click and press-menu strips.
    func showNewTabMenu(anchor: NSView? = nil, native: Bool = false) {
        guard let menu = contextMenuProvider?(.newTabButton), !menu.items.isEmpty else { return }
        hoverCards.dismiss(.action)
        let anchor = anchor ?? newTabButton, fromChooser = anchor === newTabMenuButton
        let finish = { [weak self] in
            self?.menuTracking.end(); if fromChooser { self?.newTabMenuButton.isHighlighted = false }; self?.updateChooserReveal()
        }
        if fromChooser { newTabMenuButton.isHighlighted = true }
        let origin = CmuxPopoverAnchor.menuPoint(for: anchor, in: self, gap: 2)
        menuTracking.begin(menu, fromNewTabButton: !fromChooser)
        updateChooserReveal()
        if let presentNewTabMenu { presentNewTabMenu(menu, origin, self); finish(); return }
        if native { menu.popUp(positioning: nil, at: origin, in: self); finish(); return }
        GlassMenu.popUpOrFallback(menu, from: anchor, preferred: .below, onClose: finish) {
            menu.popUp(positioning: nil, at: origin, in: self)
        }
        // Opened by a press (the ⌄, a press-menu +, a hold on +) still held: it picks on release.
        newTabMenuPressHeld = NSEvent.pressedMouseButtons & 1 != 0
    }

    private func trackNewTabMenuPress(_ event: NSEvent) {
        _ = GlassMenu.trackPress(event, anchoredTo: newTabMenuButton) || GlassMenu.trackPress(event, anchoredTo: newTabButton)
    }

    /// Closes a tab once (a tab the model dropped is closing already). Mouse closes enter
    /// closing mode first; `point` is the close button press (`TabClosingModeHit`).
    func close(_ id: TabID, source: TabCloseSource, at point: CGPoint? = nil) {
        guard model.tab(id) != nil else { return }
        if source.entersClosingMode {
            closingModeWidth = TabLayoutEngine.closingModeWidth(afterClosing: id, in: result, current: closingModeWidth)
            if let point { closingHit.closePressed(at: convert(point, to: tabsClip)) }
            closingWatch.begin()
        }
        model.send(.close(id, source: source))
    }

    /// In closing mode, the tab whose close button is arriving under `point`.
    func arrivingCloseTab(at point: CGPoint) -> TabID? {
        closingModeWidth == nil ? nil : closingHit.tab(at: convert(point, to: tabsClip), in: self)
    }
}
