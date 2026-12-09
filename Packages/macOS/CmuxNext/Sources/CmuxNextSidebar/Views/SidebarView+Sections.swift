import AppKit
import CmuxNextDesign

// Pinned item sections above and below the workspace list
// (plans/cmux-next/sidebar-sections.md). The footer section
// (`SidebarLayoutDocument.bottomSectionID`: the profile control, with the
// space dots in its row) is outside the capped, scrolling band below the
// list: it is pinned at the sidebar's bottom. The band below the list draws
// only app-contributed sections; ordinary item
// sections remain undrawn since cx-n0i9 (All chats is on the New Tab page).
extension SidebarViewComponents {
    /// Every region that draws layout items, the footer first.
    var bandRegions: [SidebarRegionView] { [footerRegion, belowRegion, aboveRegion] }

    func buildBands() {
        for (scroll, region) in [(aboveScroll, aboveRegion), (belowScroll, belowRegion)] {
            // Only the items the band shows get views, as a list block's (a long Pinned band, the remote machines' chats).
            region.realizesItems(in: scroll)
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            SystemScrollers.followThin(scroll, scrollOnly: true)
            scroll.automaticallyAdjustsContentInsets = false
            scroll.contentView.drawsBackground = false
            scroll.verticalScrollElasticity = .none
            scroll.documentView = region
        }
        for region in bandRegions {
            region.liftHost = self
            wireItems(region)
            region.appView = { [weak self] section in
                section.contribution.flatMap { self?.appSections?.makeView(for: $0) }
            }
            // A drop gives the layout the order the band showed (R77).
            region.onReorder = { [weak self] subject, shown in
                guard let self, let op = SidebarRegionReorder.op(for: subject, shown: shown, document: self.model.layout) else { return }
                // On the document a band reorder is one sidebar.move (sidebar-v2 S5).
                if let doc = self.model.docDrag, case let .itemMove(id, section, index) = op {
                    return doc.drop([id.rawValue], SidebarDocDrag.target(section, index: index, moving: [id.rawValue], layout: self.model.layout))
                }
                self.model.send(.layout(op))
            }
        }
        // The sidebar document draws its sections in the list (one renderer); their regions take the same activation and menus.
        list.configureBlockRegion = { [weak self] region in
            guard let self else { return }
            self.wireItems(region)
            // A double-click on a pinned workspace's row renames it in place, through the one rename every entry
            // point uses (F2, Return, the menu's Rename: `beginRename(workspace:)`).
            region.onRenameItem = { [weak self, weak region] id in
                guard let workspace = region?.itemView(id)?.info.workspace else { return }
                self?.list.inlineRename.begin(.workspace(workspace))
            }
            // Read the list's provider at right-click time: a block region made before the app set it
            // (the first layout after launch) kept nil, and a pinned workspace's tile opened no menu.
            region.contextMenuProvider = { [weak self] target in self?.list.contextMenuProvider?(target) }
            region.appView = { [weak self] section in section.contribution.flatMap { self?.appSections?.makeView(for: $0) } }
        }
        // The launch stops waiting for the document (it came, or never will): the bands lay out again.
        model.onAwaitsDocumentChange = { [weak self] in self?.bandsDirty = true; self?.needsLayout = true }
        SidebarPinDrops.install(self)
        // A Shift range runs from the tiles pinned above the list into its rows (#27701).
        list.leadingSelectionOrder = { [weak self] in self?.aboveRegion.content?.workspaceOrder ?? [] }
        // The footer row's items (the profile control) do not drag; its space
        // dots reorder by their own drag, dropped on the footer band
        // (`ProfileBarView+DotDrag`). App sections in the band below use the
        // same section drag and reorder path as the top band.
        footerRegion.allowsDrag = false
        footerRegion.emptySpaceTarget = .footer
        addSubview(aboveFade)
        addSubview(belowFade)
        addSubview(footerRegion)
        wantsLayer = true
        aboveLine.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
        layer?.addSublayer(aboveLine)
    }

    /// A region's item activation and section folding (the bands and the list's blocks).
    private func wireItems(_ region: SidebarRegionView) {
        region.liftHost = self
        region.workspacePin = { [weak self] in self?.model.workspacePin }
        region.workspaceSetPinned = { [weak self] in self?.model.workspaceSetPinned }
        region.onCloseWorkspace = { [weak self] id in self?.model.send(.close([id])) }
        region.sectionDropTarget = { [weak self] id, point in
            self.flatMap { SidebarAppSectionDrops.target($0, section: id, at: point) }
        }
        region.onSectionDrop = { [weak self] op in self?.model.send(.layout(op)) }
        region.onActivateWithModifiers = { [weak self, weak region] id, flags in
            // The profile control opens its menu over itself.
            if let view = region?.itemView(id), view.showsAvatar, self?.footerBand.showProfileMenu(from: view) == true { return }
            // A pinned workspace's tile selects as its row does: Shift the drawn range, Cmd toggles (#27701).
            if let workspace = region?.itemView(id)?.info.workspace,
               self?.list.modifierSelect(workspace, flags: flags.intersection(.deviceIndependentFlagsMask)) == true { return }
            self?.model.send(.activateItem(id, opensWorkspace: flags.contains(.option)))
        }
        region.onToggleSection = { [weak self] id in self?.model.send(.toggleLayoutSection(id)) }
        // Edit mode's ✕: the menu's Remove (one undo step, the document's own op).
        region.onRemoveItem = { [weak self] id in self?.model.send(.layout(.itemRemove(id))) }
        region.isEditing = isEditingItems && region !== footerRegion
    }

    /// Gives the three regions their sections: the band above the list,
    /// the band below it without the footer section, and the footer section
    /// alone (when it is in the band below).
    /// `reloadsList` false: the caller reloads the list right after (one reload for the rows and the blocks).
    func updateBands(reloadsList: Bool = true) {
        let width = bounds.width
        bandsFollowHeight = false // `appHeights` sets it for an app section sized from the sidebar's height
        var hidden = SidebarItemInfo.hiddenItems(in: model.layout.sections, infos: model.resolvedItemInfo)
        // `sidebar.showProfileControl` off (cx-wab7m): the profile button draws in no band.
        if !design.sidebarSections.showProfileControl {
            for section in model.layout.sections { hidden.formUnion(section.items.filter { $0.ref == .builtIn(.account) }.map(\.id)) }
        }
        let (above, below) = model.layout.bands(room: model.activeProfileID?.rawValue)
        let apps = model.suppressedApps
        let shownAbove = model.placingTransientItems(in: above.presenting(hidingItems: hidden, apps: apps))
        let shownBelow = below.presenting(hidingItems: hidden, apps: apps)
        let isFooter = { (section: LayoutSection) in section.id == SidebarLayoutDocument.bottomSectionID }
        // App sections in the scrolling area after the list (`defaultRegion: "middle"`): they draw after it.
        let appsAfterList = shownBelow.filter { $0.content == .app && $0.region == .middle }
        let look = SidebarSectionTunables.currentLook
        // The footer keeps the full row (its avatar and search); the bands' rows are the band's.
        let footerBase = SidebarRegionMetrics.standard
        // The bands' rows end where the list's do, `rowEdgeGap` from the sidebar's edge (Leo 2026-10-27); the footer keeps its own.
        var metrics = SidebarRegionMetrics.bands
        metrics.trailingTrim = SidebarStyle.rowTrailingTrim
        // The selection is not content: `showActiveTopItem` marks its item active (its glyph, accessibility).
        var selectedInfos = model.resolvedItemInfo
        for transient in model.transientTopItems { selectedInfos[transient.item.id] = transient.info }
        let busyUnread = SidebarBusyUnreadMark.tunable.value
        func content(_ sections: [LayoutSection], metrics shown: SidebarRegionMetrics? = nil) -> SidebarRegionView.Content {
            SidebarRegionView.Content(sections: sections.map(titled), infos: selectedInfos, collapsed: model.collapsedLayoutSections,
                                      look: look, metrics: shown ?? metrics, drawsLines: Borders.drawsLines, appHeights: appHeights(sections, width: width),
                                      fontSize: SidebarStyle.titleFont.pointSize, busyUnreadMark: busyUnread)
        }
        if model.docDrag != nil {
            // The sidebar document (one renderer): its sections draw in the list, in document order; the band
            // above keeps only the client's items with nothing to follow. One anchored after an item the
            // document shows (Channels after Home) draws right after it in its block.
            // Pinned workspaces now draw natively as unified list rows in `sec_pinned` (`SidebarDocListing`),
            // never as `.block` subviews; keep only non-workspace items (links, tabs, apps) in Pinned's block.
            let docSections = (model.placingTransientItems(in: above.presenting(hidingItems: hidden, apps: apps), anchoredOnly: true)
                + appsAfterList).map(titled).map { section in
                    switch SidebarPinnedState.workspaceRenderMode(for: section.id, usesDocument: true) {
                    case .unifiedListRows:
                        var section = section
                        section.items.removeAll { $0.ref.kind == LayoutItemRef.workspaceKind }
                        return section
                    case .blockItems:
                        return section
                    }
                }
            // Only the blocks' own items' infos: another item's change does not reload the list.
            let shownIDs = Set(docSections.flatMap(\.items).map(\.id))
            // A block's rows end where the list's other rows do, `rowEdgeGap` from the edge (`rowTrailingTrim`): a
            // row's pill is inset `horizontalInset` in its frame, as the region metrics' inset is.
            var listMetrics = metrics
            listMetrics.trailingTrim = SidebarStyle.rowTrailingTrim
            // A band whose groups sit between its items draws one block per run, each under its group's rows.
            let cut = SidebarBandRuns.cut(docSections, orders: model.bandOrders, groups: model.bandGroups)
            let blocks = SidebarListBlocks(sections: cut.sections, bands: cut.bands,
                                           infos: selectedInfos.filter { shownIDs.contains($0.key) }, collapsed: model.collapsedLayoutSections, look: look,
                                           metrics: listMetrics,
                                           drawsLines: Borders.drawsLines, appHeights: appHeights(docSections, width: width), busyUnreadMark: busyUnread)
            let loose = model.placingTransientItems(in: []).map { section in
                var section = section
                section.items.removeAll { shownIDs.contains($0.id) }
                return section
            }
            aboveRegion.update(content(loose.filter { !$0.items.isEmpty }), width: width)
            // Only the items' looks changed (a pinned workspace's status or progress, a badge): drawn in place.
            if list.givenBlocks != blocks, !(reloadsList && list.patchBlocks(blocks)) {
                list.blocks = blocks
                // The document changed under the list (an item added, a section an agent filled): calm, not under the pointer.
                if reloadsList { list.showModelChange(animates: true) }
            }
        } else {
            aboveRegion.update(content(shownAbove), width: width)
            if list.givenBlocks != nil {
                list.blocks = nil
                list.reload(animated: false)
            }
        }
        // The bottom slot is reserved for app views. Ordinary item sections
        // remain stored but undrawn, as cx-n0i9 decided.
        let bottomApps = model.layout.appSections(in: .bottom, room: model.activeProfileID?.rawValue)
            .presenting(hidingItems: hidden, apps: apps) + (appSections?.providedSections ?? [])
        // Without the document the list draws no blocks: the apps after it take the band below it.
        // A launch whose saved sidebar drew the document waits for its blocks (`awaitsDocument`): the apps after the
        // list draw once, in the list, rather than in the band and then in the list.
        let bandApps = (model.docDrag == nil && !model.awaitsDocument ? appsAfterList : []) + bottomApps
        belowRegion.update(content(bandApps), width: width)
        let footer = shownBelow.filter(isFooter)
        // The footer line ends on the bottom margin, not on the section's padding over it.
        var footerMetrics = footerBase
        footerMetrics.bottomPadding = footerBand.footerBottomPadding(rowHeight: footerBase.rowHeight)
        footerRegion.update(content(footer, metrics: footerMetrics), width: width)
        releaseAppSections(shown: shownAbove + appsAfterList + bottomApps + footer)
    }

    /// Draws the one selection on the top item it names, in every band and list block: the old and new
    /// item repaint, nothing lays out (a workspace switch to a workspace with a tile, I6).
    /// The multi-selection draws on the pinned workspaces' tiles the same way (#27701).
    func showActiveTopItem() {
        let active: LayoutItemID? = if case let .topItem(id)? = model.selectedItem { id } else { nil }
        for region in [aboveRegion, belowRegion, footerRegion] { (region.activeItem, region.selectedWorkspaces) = (active, model.selection) }
        list.activeTopItem = active
        list.selectedWorkspaces = model.selection
    }

    /// App sections no band shows any more release their content; one that
    /// moved between bands is still shown and keeps it.
    private func releaseAppSections(shown: [LayoutSection]) {
        let live = Set(shown.filter { $0.content == .app }.compactMap(\.contribution))
        for gone in shownAppContributions.subtracting(live) { appSections?.release(gone) }
        shownAppContributions = live
    }

    /// Lays out the bands between `top` and the bottom: the pinned footer
    /// section at the bottom, `footerHeight` (dots, cards) above the band
    /// below the list; returns the list's frame between the bands. Call
    /// `updateBands()` first. `collapse` of the footer section's height goes to the list and the band
    /// below it: the footer faded out in Minimal Mode (``SidebarFooterCollapseMotion``); the section keeps its frame.
    func layoutBands(top y: CGFloat, footerHeight: CGFloat, collapse: CGFloat = 0) -> NSRect {
        let b = bounds
        // The footer section takes its full height, never capped or scrolled, over the bottom margin.
        let footerPinned = footerRegion.layoutResult.height, inset = SidebarStyle.bottomInset
        footerRegion.frame = NSRect(x: 0, y: b.height - inset - footerPinned, width: b.width, height: footerPinned)
        // What the bands and the list stand on: the footer section, less what Minimal Mode hands them.
        let pinned = footerPinned - min(max(0, collapse), footerPinned)
        // Pinned item sections above and below the list, each capped at
        // its share of the height (then it scrolls inside).
        let available = max(0, b.height - y - footerHeight - pinned - inset)
        let look = SidebarSectionTunables.currentLook
        let (aboveHeight, belowHeight) = SidebarBandHeights.resolve(
            above: aboveRegion.layoutResult, below: belowRegion.layoutResult, available: available,
            preferences: SidebarAppHeights.preferences(below: belowRegion), minimumList: SidebarDensityTokens.rowHeight * 3,
            bandFloor: SidebarRowTokens.current.band.listRowHeight + Metrics.space2)
        aboveFade.frame = NSRect(x: 0, y: y, width: b.width, height: aboveHeight)
        size(aboveRegion, in: aboveScroll, width: b.width)
        // The band below sits on the footer section; the dots and cards go above it.
        belowFade.frame = NSRect(x: 0, y: b.height - inset - pinned - belowHeight, width: b.width, height: belowHeight)
        size(belowRegion, in: belowScroll, width: b.width)
        let listY = y + aboveHeight
        layoutBandLine(aboveY: listY, look: look, showsAbove: aboveHeight > 0)
        return NSRect(x: 0, y: listY, width: b.width, height: max(0, available - aboveHeight - belowHeight))
    }

    /// An app section without its own title takes the provider's title.
    private func titled(_ section: LayoutSection) -> LayoutSection {
        guard section.content == .app, section.title == nil, let contribution = section.contribution else { return section }
        var section = section
        section.title = appSections?.title(for: contribution)
        return section
    }

    /// Content heights of the app sections that have a view (presented apps).
    private func appHeights(_ sections: [LayoutSection], width: CGFloat) -> [LayoutSectionID: CGFloat] {
        guard let provider = appSections else { return [:] }
        var heights: [LayoutSectionID: CGFloat] = [:]
        for section in sections where section.content == .app {
            guard let contribution = section.contribution, provider.makeView(for: contribution) != nil else { continue }
            bandsFollowHeight = true
            heights[section.id] = SidebarAppHeights.height(provider, contribution, width: width, sidebarHeight: bounds.height)
        }
        return heights
    }

    /// Sizes a band's document; when its height changes the band shows its
    /// top again (a stale offset would leave the top fade on).
    private func size(_ region: SidebarRegionView, in scroll: NSScrollView, width: CGFloat) {
        let height = region.layoutResult.height
        guard region.frame.size != NSSize(width: width, height: height) else { return }
        let grew = region.frame.height != height
        region.frame = NSRect(x: 0, y: 0, width: width, height: height)
        defer { region.realizeItems() } // the items the band's new size shows
        if grew {
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    /// The hairline under the band above (the quiet and lines looks);
    /// `appearance.borders` none hides it. The footer has no line over it
    /// (SIDEBAR-FOOTER-MINIMAL).
    private func layoutBandLine(aboveY: CGFloat, look: SectionsLookVariant, showsAbove: Bool) {
        let width = Metrics.dividerThickness
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Inset like the rows' pills (one gutter, Leo 2026-10-13), so its ends line up with theirs.
        let inset = list.inset
        aboveLine.frame = NSRect(x: inset, y: aboveY - width, width: max(0, bounds.width - inset * 2), height: width)
        // No line under a band that ends in Home's section (Lawrence 2026-11-13: "get rid of line under "home"").
        let endsInHome = aboveRegion.layoutResult.sectionIDs.last == SidebarLayoutDocument.topSectionID
        aboveLine.isHidden = !(look.drawsBandLines && showsAbove) || endsInHome
        performWithTheme { aboveLine.backgroundColor = Palette.separator.cgColor }
        CATransaction.commit()
    }

    /// Puts the card stack (R114) in the sidebar and returns its height.
    func attachFooterCards() -> CGFloat {
        guard let cards = footerCards else { return 0 }
        if cards.superview !== self { addSubview(cards) }
        return cards.isHidden ? 0 : cards.fittingSize.height
    }

    /// A space switch (R99): the list shows the new space's rows in the frame of the switch, as a browser shows
    /// a tab (Lawrence 2026-11-10: a press on a space "instantly switches"). After a swipe the list takes the
    /// page's place. A dot, a key, the wheel, the palette and the CLI all end here too: their switch slides the
    /// old rows' picture out and the new rows in from the new space's side, as in Arc (`prepareSwitchSlide`).
    /// `left` is the space the list showed, `shown` the model's now: a space shown again takes the rows the list
    /// kept for it (`SidebarListView.showSpace`).
    func showSpace(leaving left: ProfileKey?, entering shown: ProfileKey?) {
        let slide = spacePaging.prepareSwitchSlide(leaving: left, entering: shown)
        spacePaging.modelDidSwitch()
        list.showSpace(leaving: left, entering: shown)
        slide?()
    }
}
