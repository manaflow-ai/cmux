import AppKit
// Row view reuse through `rowPool`: views exist only for rows near the
// viewport, and leaving rows return to the pool.
extension SidebarListViewComponents {
    /// `rebinding`: with no parked view of `key`, take another parked row's
    /// view of the same kind (the view is placed, never animated, so nothing
    /// flies in from its old row, cx-ai79). `spareFirst`: a workspace row
    /// takes a spare before another row's view (`SidebarRowViewPool.take`).
    func dequeue(_ key: SidebarRowKey, rebinding: Bool = false, spareFirst: Bool = false) -> SidebarRowView {
        let view = rowPool.take(for: key, rebinding: rebinding, spareFirst: spareFirst)
        view.isHidden = false
        view.clearFoldClip() // a fold's mask belongs to the row it clipped
        wire(view, key: key)
        scheduleSpareRow() // the next one, once this turn's frame committed
        return view
    }
    /// A row view that leaves the list parks hidden in place: taking it out of the window and adding
    /// it back on each scroll realization re-registered its controls' constraints and window state
    /// (16% of the main thread while scrolling 1,000 rows, perf round 2). A view in another superview
    /// (a lift) leaves it, and a view the pool evicts leaves the list.
    func recycle(_ view: SidebarRowView) {
        release(view)
        if view.superview === self { view.isHidden = true } else { view.removeFromSuperview() }
        for evicted in rowPool.put(view) where evicted.superview === self { evicted.removeFromSuperview() }
    }
    /// What a view sheds when it stops standing for its row, parked (`recycle`) or handed straight to another row
    /// (`scrollView(for:leavers:)`): its pending closes and fades, its fold clip, a stuck header's raise and veil, its
    /// springs and its hover.
    func release(_ view: SidebarRowView) {
        // Invalidate before stopping springs: their completion may still arrive after this view is reused.
        view.reuseGeneration &+= 1
        if view.closingEnd != nil { geometryPass.foldingRows[ObjectIdentifier(view)] = nil }
        view.closingEnd = nil
        fadingRows[ObjectIdentifier(view)] = nil
        view.clearFoldClip()
        view.layer?.zPosition = 0 // a stuck header's raise belongs to the header it stood for
        view.isVeiled = false // as does the cover over a row under it
        // A parked view must not retain a render-server move from the list it just left. In
        // particular, a non-animated reload removes a row by recycling it directly, without
        // passing it through RowMotion.run's stop set; leaving its additive spring active would
        // keep the hidden row in the next layout's motion probe and on a later dequeue.
        SidebarDragSpring.stop([view])
        if view.key == hoveredKey {
            hoveredKey = nil
            view.clearHoverImmediately()
        }
    }
    /// A close owns only the lifetime it started in; a calm reload can already have reused its view.
    func finishLeaving(_ view: SidebarRowView, generation: Int) {
        guard view.reuseGeneration == generation else { return }
        geometryPass.foldingRows[ObjectIdentifier(view)] = nil
        fadingRows[ObjectIdentifier(view)] = nil
        guard !rowViews.values.contains(where: { $0 === view }) else { return }
        recycle(view)
    }
    /// Per-key callbacks, set on every dequeue so recycled views never keep
    /// a previous row's target.
    func wire(_ view: SidebarRowView, key: SidebarRowKey) {
        // Only the row's own view tells the Metal list: a template is never under the pointer.
        view.onControlsLit = { [weak self, weak view] lit in
            guard let self, let view, self.rowViews[key] === view else { return }
            self.metal?.noteLit(key, lit)
        }
        switch (key, view) {
        case let (.workspace(id), view as WorkspaceRowView):
            view.wire(id, in: self)
        case let (.item(id), view as SidebarItemListRowView):
            // A link, tab or app row runs as the band's item does (AXPress too).
            view.onSelect = { [weak self] in self?.model.send(.activateItem(LayoutItemID(id))) }
        case (.block, let view as SidebarBlockRowView):
            // On every dequeue: a parked block comes back in the sidebar's state now (its edit mode).
            view.region.docList = self
            // The block's items realize as the list's rows do: only those in the list's realization rect, at the block's
            // row (its layout slot, not its view's frame, which a recycled view has not taken yet). Unvirtualized long lists.
            view.region.itemWindow = { [weak self, weak view] in
                guard let self, let view, let row = self.displayed.row(for: view.key) else { return nil }
                let realize = self.realizationRect()
                // The Metal list draws a block from a template (`SidebarMetalList.template`): every item.
                guard !realize.isNull else { return self.metal == nil ? .null : NSRect(x: -1e6, y: -1e6, width: 2e6, height: 2e6) }
                return NSRect(x: -1e6, y: realize.minY - row.y, width: 2e6, height: realize.height)
            }
            configureBlockRegion?(view.region)
        case let (.group(id), view as GroupHeaderRowView) where SidebarGroup.hostMachine(id) != nil:
            // A remote group: its more button shows the machine's menu (no group editor: it has no name or color of
            // its own), and its + makes a workspace on the machine, as the machine header's did.
            let machine = SidebarGroup.hostMachine(id)
            view.onMore = { [weak self] in self?.groupEditing.showMenu(id) }
            view.onEdit = view.onMore
            view.onAdd = { [weak self] in self?.model.send(.newWorkspace(machine: machine, group: nil)) }
            view.isEditing = false
            view.isKeyboardFocused = showsFocusRing && focusedGroup == id
        case let (.group(id), view as GroupHeaderRowView):
            view.onMore = { [weak self] in self?.groupEditing.showMenu(id) } // VoiceOver's full menu; the chip and more button edit
            view.onEdit = { [weak self] in self?.groupEditing.open(id, from: .moreButton) }
            // The header's + runs the editor's New Workspace in Group (one action path).
            view.onAdd = onGroupEditorItem == nil ? nil : { [weak self] in self?.onGroupEditorItem?(id, "workspaceGroup.newWorkspace") }
            // A pinned header's Unpin runs the editor's Unpin Group (one action path, #27700).
            // The button takes its click before the list's mouseDown, so it closes an open editor itself: the editor's
            // Pin row was titled when it opened and would read Unpin Group still.
            view.onUnpin = onGroupEditorItem == nil ? nil : { [weak self] in
                guard let self else { return }
                if groupEditor.isVisible { groupEditor.hide() }
                onGroupEditorItem?(id, "workspaceGroup.togglePin")
            }
            view.isEditing = groupEditor.shownGroup == id
            view.isKeyboardFocused = showsFocusRing && focusedGroup == id
        case let (.emptyGroup(id), view as EmptyGroupRowView):
            // The same New Workspace in Group as the header's + (one action path).
            view.onAdd = onGroupEditorItem == nil ? nil : { [weak self] in self?.onGroupEditorItem?(id, "workspaceGroup.newWorkspace") }
        case (.doneFold, let view as SidebarDoneFoldRowView), (.showMore, let view as SidebarDoneFoldRowView):
            view.onToggle = { [weak self] in
                guard let self else { return false }
                return SidebarFoldAction(list: self).toggle(key)
            }
        case (.listHeader, let view as ListHeaderRowView):
            view.screenButton.onPress = { [weak self] in self?.model.send(.shareScreen(.local)) }
        case let (.section(sectionID), view as SectionHeaderRowView):
            if case let .machine(machine) = sectionID {
                view.allowsAdd = true
                view.onAdd = { [weak self] in self?.model.send(.newWorkspace(machine: machine, group: nil)) }
                // The header's own action at press time: a reused header may now head another kind of machine.
                view.screenButton.onPress = { [weak self, weak view] in
                    guard let intent = view?.screenAction else { return }
                    self?.model.send(intent)
                }
            } else {
                view.allowsAdd = false
                view.onAdd = nil
                view.screenButton.onPress = nil
            }
        default:
            break
        }
    }
}
