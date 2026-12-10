import AppKit
import CmuxNextDesign

// The sidebar document's one section renderer (sidebar-v2): the list draws
// every section in document order. A machine section's rows, and the groups
// of Pinned and custom sections, are list rows; the other items of Pinned,
// custom and app sections draw in their section's own arrangement (tiles, a
// grid, one line, item rows) in one block row (`SidebarRowKey.block`) whose
// region is the band's drawing, so tiles and rows look as before. One drag
// serves them all: a row or a tile lifts, `SidebarDragGeometry` hit-tests
// the list rows and the block items with the drag's one `drag_begin` table,
// and the drop opens a gap where it goes (the list's gap, or a tile slot
// that the block's items make way for, animated as the list's rows) or
// highlights the group header it goes into.

/// Where a drag opens a gap in a block: the block's key (its section's id, or the key of a band's run,
/// `SidebarBandRuns`) and the index among that block's items.
struct SidebarBlockGap: Hashable {
    var section: String
    var index: Int
}

/// A dropped drag kept on screen until its move lands (`SidebarListView.settling`).
struct SidebarSettlingDrop {
    let drag: SidebarListDrag
    /// The drop's change (`SidebarDocStore.lastIntentKey`): its refusal or no-op ends the settle.
    var key: String?
    /// The list's structure and the blocks when the drop was sent: either changing ends the settle.
    var revision: UInt64
    var blocks: SidebarListBlocks?
    /// The card reached its slot before the model showed the drop: it holds the slot until then.
    var landed = false
    /// What the card's landing runs once it is done.
    var then: (@MainActor () -> Void)?
}

/// What the blocks draw: the shown sections of the document (the ones before
/// the machine lists, presented as the band presented them) and the band's
/// drawing inputs.
struct SidebarListBlocks: Equatable {
    /// The transient item a gap holds: drawn invisible, it makes the block's items make way.
    static let gapID = LayoutItemID(LayoutItemID.transientPrefix + "sidebar-gap")
    /// One entry per block row, by its key: a section under its id; a band cut into runs (`bands`) under each
    /// run's key, the section with that run's items.
    var sections: [String: LayoutSection]
    /// The bands whose groups sit between their items, by section id: each draws one block row per run
    /// (`SidebarBandRuns.cut`).
    var bands: [String: SidebarBandRuns] = [:]
    var infos: [LayoutItemID: SidebarItemInfo]
    var collapsed: Set<LayoutSectionID>
    var look: SectionsLookVariant
    var metrics: SidebarRegionMetrics
    var drawsLines: Bool
    var appHeights: [LayoutSectionID: CGFloat]
    var busyUnreadMark: SidebarBusyUnreadMark = .blueDot

    /// Block `id` is a section pinned above the workspaces (Home, the App Store, pinned workspaces), not an app
    /// section that draws after the list.
    func isAbove(_ id: String) -> Bool { sections[id]?.region == .top }

    /// The same sections, drawing inputs and heights of app sections as `other`, whatever their items' infos.
    func differsOnlyInInfos(from other: SidebarListBlocks) -> Bool {
        var same = other
        (same.infos, same.busyUnreadMark) = (infos, busyUnreadMark)
        return same == self
    }

    /// The document sections the blocks draw: one per band, however many runs it is cut into.
    var sectionIDs: [String] { sections.keys.filter { SidebarBandRuns.group(ofKey: $0) == nil } }

    /// The keys of section `id`'s blocks, in the list's order.
    func keys(of id: String) -> [String] { bands[id]?.runs.map(\.key) ?? [id] }

    /// Section `id`'s items in every block that draws them, in order.
    func items(of id: String) -> [LayoutItem] { keys(of: id).flatMap { sections[$0]?.items ?? [] } }

    /// The key of the block that draws `item` of section `id`.
    func key(of item: String, section id: String) -> String { bands[id]?.run(of: item)?.key ?? id }

    /// The block rows each cut band draws under its groups (`SidebarLayoutOptions.blockRuns`).
    var blockRuns: [String: [String]] { bands.mapValues(\.laterKeys) }

    /// Whether the bands are cut where `groups` (the top-level groups each section lists rows of) and `orders`
    /// put them now: false when a group started or stopped listing here, so the runs are cut again.
    func cutIsCurrent(orders: [String: [String]], groups: [String: Set<String>]) -> Bool {
        for id in sectionIDs {
            guard let section = sections[id], section.content == .items else { continue }
            var whole = section
            whole.items = items(of: id)
            guard SidebarBandRuns.cut([whole], orders: orders, groups: groups).bands[id] == bands[id] else { return false }
        }
        return true
    }

    /// These blocks with every run of item rows cut into lines (`SidebarBandRuns.lined`): what the list draws while
    /// a group is dragged, so the group has a place between any two rows of a run (`SidebarListView+LineBlocks`). A
    /// section's runs are cut when it draws its items as rows on no card and is not folded; one that no group cuts
    /// gets a band of its one run for it. The top section's rows stay one block (Home's section takes no group), as
    /// do the sections in `skip`. Equal to these blocks when nothing is cut.
    func lined(skipping skip: Set<String> = []) -> SidebarListBlocks {
        var cut = self
        for id in sectionIDs where id != SidebarLayoutDocument.topSectionID.rawValue && !skip.contains(id) {
            guard let lead = sections[id], lead.content == .items, !collapsed.contains(lead.id),
                  SectionFlow.mode(lead, look: look) == nil, !SidebarRegionLayout.isCarded(lead, look: look) else { continue }
            let all = items(of: id)
            let band = bands[id] ?? SidebarBandRuns(section: id, items: all.map(\.id.rawValue), groups: [], order: [])
            let lines = band.lined
            guard lines != band else { continue }
            let items = Dictionary(all.map { ($0.id.rawValue, $0) }, uniquingKeysWith: { first, _ in first })
            for run in lines.runs {
                var part = lead
                part.items = run.items.compactMap { items[$0] }
                // The section's header is the leading run's.
                if run.after != nil { part.showsTitle = false }
                cut.sections[run.key] = part
            }
            cut.bands[id] = lines
        }
        return cut
    }

    /// Section `id`'s runs as these blocks draw them: each run's own block with the lines cut from it (`lined`).
    func lineRuns(of id: String) -> [(key: String, lines: [String])] {
        var runs: [(key: String, lines: [String])] = []
        for key in keys(of: id) {
            if SidebarBandRuns.isLine(key), !runs.isEmpty { runs[runs.count - 1].lines.append(key) } else { runs.append((key, [])) }
        }
        return runs
    }

    /// Section `id` without `hiding` and with a gap at `gap` (an index among the items left), as wide as the first hidden item.
    /// `joinsAbove`: a block drawn right before it, so the two keep one band's spacing (the list's row gap between them,
    /// or a section gap and its line in a lines look; the band's padding only at the run's top). A block has no bottom padding in the list: the list puts its row
    /// spacing (or the next block's top edge) under the last item, so the rows under the pins follow as rows follow
    /// rows (Leo 2026-10-21). The Chief's top section too: no extra gap under it (Lawrence 2026-11-28).
    /// `joinsHome`: that block is Home's section, so no line separates them (Lawrence 2026-11-13); the gap stays.
    /// `underRun`: that block is a run's row (`SidebarBandRuns`: a run after a group, a line), which the list follows
    /// by its row spacing as it follows any row; this block then adds only what its seam has over that.
    func content(_ id: String, hiding: Set<String>, gap: Int?, joinsAbove: Bool = false, joinsHome: Bool = false,
                 underRun: Bool = false) -> SidebarRegionView.Content? {
        guard var section = sections[id] else { return nil }
        // A band's later run (`SidebarBandRuns`) draws under its group's rows; a folded section shows none.
        let followsGroup = SidebarBandRuns.group(ofKey: id) != nil
        if followsGroup, collapsed.contains(section.id) { return nil }
        section.items.removeAll { hiding.contains($0.id.rawValue) }
        var infos = infos
        if let gap {
            let moving = sections.values.lazy.flatMap(\.items).first { hiding.contains($0.id.rawValue) }
            let slot = LayoutItem(id: Self.gapID, ref: moving?.ref ?? .builtIn(.home), showsLabel: moving?.showsLabel ?? true, span: moving?.span,
                                  label: moving?.label)
            if let moving { infos[Self.gapID] = infos[moving.id] }
            section.items.insert(slot, at: min(max(0, gap), section.items.count))
        }
        var edges = metrics
        // A look with no line between sections (Quiet, the default) keeps the list's one row gap at the seam, so
        // Home to the first pin steps as pin to pin does (Lawrence 2026-11-11); a lines look keeps the gap its line needs.
        if joinsAbove {
            (edges.topPadding, edges.leadingSeparator) = look.separatesSections ? (metrics.sectionGap, !joinsHome) : (metrics.rowGap, false)
            if underRun, let padding = edges.topPadding { edges.topPadding = max(0, padding - metrics.rowGap) }
        }
        // A later run follows its group's rows by the list's row spacing: no band padding and no line over it.
        if followsGroup {
            edges.topPadding = 0
            edges.leadingSeparator = false
        }
        // No block, the Chief's top section included, adds padding under it: the Chief row steps to the next row as
        // rows step (Lawrence 2026-11-28, undoing Lucas's 8 pt gap of 2026-11-23).
        edges.bottomPadding = 0
        return SidebarRegionView.Content(sections: [section], infos: infos, collapsed: collapsed, look: look, metrics: edges,
                                         drawsLines: drawsLines, appHeights: appHeights, busyUnreadMark: busyUnreadMark)
    }
}

/// One block row: a region that draws one document section. Its tiles and
/// rows take their own clicks, menus and drags (the drags are the list's).
final class SidebarBlockRowView: SidebarRowView {
    let region = SidebarRegionView(region: .top)

    required init(key: SidebarRowKey) {
        super.init(key: key)
        addSubview(region)
    }

    /// A block's corners stay square: its open and close clip to its bounds, and its tiles reach the corners.
    override var fillCornerRadius: CGFloat { 0 }

    /// The region's own views take the pointer (tiles, the header, an app section).
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        return region.hitTest(convert(local, to: region.superview))
    }

    /// Shows `content` on the drag's one spring (items, cards, lines; `SidebarRegionView.springShow`).
    func springShow(_ content: SidebarRegionView.Content, width: CGFloat) {
        region.springShow(content, width: width)
        region.frame = NSRect(x: 0, y: 0, width: width, height: region.layoutResult.height)
        region.realizeItems()
    }

    func show(_ content: SidebarRegionView.Content, width: CGFloat, animated: Bool) {
        region.show(content, width: width, animated: animated)
        region.frame = NSRect(x: 0, y: 0, width: width, height: region.layoutResult.height)
        // The same content at a new slot (a recycled block, the rows above it changed) shows the items now in reach.
        region.realizeItems()
    }

    override func updateLayer() {}

    override func layout() {
        super.layout()
        // The list resizes this row on a sidebar resize without configuring it again.
        region.fit(width: layoutBounds.width)
        region.frame = NSRect(x: 0, y: 0, width: layoutBounds.width, height: region.layoutResult.height)
    }
}

extension SidebarListViewComponents {
    /// The items the drag lifts (or a held drop moved), which no block draws meanwhile.
    private var blockHidden: Set<String> {
        Set(shownDrag?.docItems ?? [])
    }

    /// Block `id`'s content as drawn (with the drag's or the held drop's gap) or as the hit test's base (without it).
    func blockContent(_ id: String, includeGap: Bool) -> SidebarRegionView.Content? {
        let gap = includeGap ? shownDrag?.blockTarget.flatMap { $0.section == id ? $0.index : nil } : nil
        let above = blockAbove(id)
        return blocks?.content(id, hiding: blockHidden, gap: gap, joinsAbove: above != nil,
                               joinsHome: above == SidebarLayoutDocument.topSectionID.rawValue, underRun: above.map(endsInRun) ?? false)
    }

    /// Whether section `id`'s last block row is a run's (`SidebarBandRuns`: a run after a group, a line), which the
    /// list follows by its row spacing. A folded section draws its leading block alone, and a run whose items the
    /// drag all lifted draws nothing.
    func endsInRun(_ id: String) -> Bool {
        guard let blocks, !model.collapsedLayoutSections.contains(LayoutSectionID(id)) else { return false }
        let hidden = blockHidden
        return (blocks.bands[id]?.laterKeys ?? []).contains { key in
            blocks.sections[key]?.items.contains { !hidden.contains($0.id.rawValue) } == true
        }
    }

    /// Whether block `id` has another block right above it in the list (no rows between them), by the
    /// layout's own rules: a collapsed section or one whose groups the filter or the drag leave out lists no rows,
    /// and a section whose items lay out to nothing draws no block.
    func joinsBlockAbove(_ id: String) -> Bool { blockAbove(id) != nil }

    /// The block right above block `id` in the list (``joinsBlockAbove(_:)``), nil when rows or nothing are there.
    func blockAbove(_ id: String) -> String? {
        let sections = model.sections
        guard let index = sections.firstIndex(where: { $0.id == .custom(id) }) else { return nil }
        let matches = model.filterMatches
        var excludedGroup: GroupID?
        if case let .group(group)? = shownDrag?.payload { excludedGroup = group }
        func docID(_ section: SidebarSection) -> String? {
            if case let .custom(custom) = section.kind { custom.id } else { nil }
        }
        func listsNoRows(_ section: SidebarSection) -> Bool {
            guard let id = docID(section) else { return false }
            if model.collapsedLayoutSections.contains(LayoutSectionID(id)) { return true }
            return !section.nodes.contains { node in
                guard case let .group(group) = node, group.id != excludedGroup else { return false }
                return matches.map { matches in group.workspaces.contains { matches.contains($0.id) } } ?? true
            }
        }
        func hasBlock(_ section: SidebarSection) -> Bool {
            guard let id = docID(section), let content = blocks?.content(id, hiding: blockHidden, gap: nil) else { return false }
            return SidebarRegionView.layout(of: content, width: bounds.width).height > 0
        }
        guard index > 0, listsNoRows(sections[index - 1]), hasBlock(sections[index - 1]) else { return nil }
        return docID(sections[index - 1])
    }

    /// Ends a settling drop once its move landed (the list's structure or the blocks changed); returns it.
    func settleDrop() -> SidebarSettlingDrop? {
        guard let held = settling, model.sectionsRevision != held.revision || blocks != held.blocks else { return nil }
        settling = nil
        return held
    }

    /// The gap's frame in the list (where a dropped card lands).
    func blockGapFrame(_ gap: SidebarBlockGap) -> NSRect? {
        guard let row = displayed.row(for: .block(gap.section)), let block = rowViews[row.key] as? SidebarBlockRowView,
              let slot = block.region.itemView(SidebarListBlocks.gapID) else { return nil }
        return convert(slot.fillFrame, from: slot).clippedX(to: bounds) // as `blockSlotFrame`
    }

    /// The gap slot's frame in the list as the block lays it out with the gap
    /// (its final frame, not its animated one): the shape a card morphs to.
    func blockSlotFrame(_ gap: SidebarBlockGap) -> NSRect? {
        guard let row = displayed.row(for: .block(gap.section)), let content = blockContent(gap.section, includeGap: true) else { return nil }
        let layout = SidebarRegionView.layout(of: content, width: bounds.width)
        let slot = layout.rows.first { row in
            switch row.kind {
            case let .tile(id, _), let .chip(id, _), let .item(id, _): id == SidebarListBlocks.gapID
            default: false
            }
        }
        // The card morphs to the slot's fill (as `dragTile` lifts it), within the list's edges.
        return slot.map { $0.fillFrame.offsetBy(dx: 0, dy: row.y).clippedX(to: bounds) }
    }

    /// Shows `new` in place when it differs from the drawn blocks only in their items' looks (`infos`: a pinned
    /// workspace's status or progress, a badge, a title) and every block keeps the height the shown layout gave it
    /// (`drawnBlockHeights`): each drawn block shows its new content and no row moves. False, changing nothing,
    /// otherwise: an item added, moved or hidden, a height change (a chip that wraps), another input, a change held
    /// under the pointer (the shown layout is older than `blocks`), a drag, drop or landing under way. The caller
    /// then lays the list out again. Before, each progress report of a pinned workspace laid out every row of the
    /// list (400 rows, about 4 times a second in the CMUX NEXT Stable `sidebar.400.ticking` bench, whose first
    /// workspace is pinned and ticking).
    func patchBlocks(_ new: SidebarListBlocks) -> Bool {
        guard let old = givenBlocks, let drawn = drawnBlockHeights, old.differsOnlyInInfos(from: new), !holdsModelChange,
              drag == nil, settling == nil, landing == nil, external == nil else { return false }
        let byUser = model.followsUserIntent
        return SidebarPerfCounters.timed {
            // Under the pointer, a change nobody here asked for waits when it moves an item in a block (an inline
            // chip that widens moves the chips after it, calm-sidebar-movement); one that moves nothing (a pinned
            // row's status or progress) draws now.
            let held = !byUser && holdsModelChangeNow
            let before = held ? blockItemFrames() : nil
            blocks = new
            guard blockHeights(includeGap: true) == drawn, before == nil || blockItemFrames() == before else {
                blocks = old
                return false
            }
            SidebarPerfCounters.add(.blockPatches)
            for (key, view) in rowViews {
                guard case .block = key, let row = displayed.row(for: key) else { continue }
                // A change the user asked for moves its items on the spring, as its reload would.
                configure(view, row: row, animated: byUser)
            }
            // A shown hover card reads its row's new status, and one whose anchor left closes, as after a reload.
            if let shown = hoverCard.shownID { hoverCards.contentChanged(WorkspaceHoverCardController.targetID(shown)) }
            updateHover()
            return true
        }
    }

    /// Each block's items, headers and cards where its layout at the list's width places them.
    func blockItemFrames() -> [String: [SidebarRegionRow]] {
        guard let blocks else { return [:] }
        var frames: [String: [SidebarRegionRow]] = [:]
        for id in blocks.sections.keys {
            guard let content = blockContent(id, includeGap: true) else { continue }
            frames[id] = SidebarRegionView.layout(of: content, width: bounds.width).rows
        }
        return frames
    }

    /// Each block's height at the list's width.
    func blockHeights(includeGap: Bool) -> [String: CGFloat] {
        guard let blocks else { return [:] }
        var heights: [String: CGFloat] = [:]
        for id in blocks.sections.keys {
            guard let content = blockContent(id, includeGap: includeGap) else { continue }
            heights[id] = SidebarRegionView.layout(of: content, width: bounds.width).height
        }
        return heights
    }

    /// The opacity block `id` draws at: ``aboveBlocksAlpha`` for a section pinned above the workspaces, else 1.
    func blockAlpha(_ id: String) -> CGFloat {
        blocks?.isAbove(id) == true ? aboveBlocksAlpha : 1
    }

    /// The regions of the blocks pinned above the workspaces now in the list: the hover fade
    /// (`SidebarView.setChromeRevealed`) animates them with the band, inside its Motion gate. A block
    /// configured later takes ``aboveBlocksAlpha`` in `configure`.
    var aboveBlockRegions: [SidebarRegionView] {
        rowViews.values.compactMap { view in
            guard let view = view as? SidebarBlockRowView, case let .block(id) = view.key, blocks?.isAbove(id) == true else { return nil }
            return view.region
        }
    }

    /// The blocks' regions now in the list (debug frames, the hover walk).
    var blockRegions: [SidebarRegionView] {
        rowViews.values.compactMap { ($0 as? SidebarBlockRowView)?.region }
    }

    /// A press on item `id` of block `section` moved: past the threshold the
    /// list's one drag lifts it (the tile's snapshot follows the pointer).
    func dragTile(_ id: LayoutItemID, section: String, in region: SidebarRegionView, from start: NSPoint, _ event: NSEvent) -> Bool {
        if drag == nil {
            abandonSettle()
            // An item that cannot move (Home) is refused here too, from its data, whatever view pressed it.
            guard let doc = model.docDrag, !model.locksReorder, region.isMovable(.item(id)), let view = region.itemView(id) else { return false }
            let origin = convert(start, from: nil), point = convert(event.locationInWindow, from: nil)
            guard SidebarPress.movedPastThreshold(from: origin, to: point) else { return false }
            endLanding()
            releaseLines() // lines an ended group drag left (`SidebarListView+LineBlocks`)
            hoverCards.dismiss(.click)
            // The card is the row's fill, as a workspace row's card is (`SidebarItemRowView.fillFrame`): a list row's
            // frame runs past its fill by the row inset on both sides.
            let frame = convert(view.fillFrame, from: view).clippedX(to: bounds)
            let shown = view.convert(frame, from: self)
            let card = NSImageView()
            card.imageScaling = .scaleNone
            if let rep = view.bitmapImageRepForCachingDisplay(in: shown) {
                view.atRest { view.cacheDisplay(in: shown, to: rep) } // the glass card is the only shape: no pointer fill
                let image = NSImage(size: shown.size)
                image.addRepresentation(rep)
                card.image = image
            }
            let lift = SidebarReorderLift.lift(card, frame: frame, in: self)
            let drag = Drag(payload: .item(id.rawValue), grabbedKey: .item(id.rawValue), hiddenKeys: [], grabOffsetY: origin.y - frame.minY,
                            gapHeight: metrics.rowHeight, lift: lift, target: nil)
            drag.grabOffsetX = origin.x - frame.minX
            drag.lastY = origin.y
            drag.tileSource = (section, id)
            drag.restFrame = NSRect(x: inset, y: frame.minY, width: indentWidth, height: metrics.rowHeight)
            drag.restShaped = false
            drag.tileRegion = region
            region.docPressedItem = id
            drag.docItems = [id.rawValue]
            drag.docAcceptance = keepingFixed(doc.begin([id.rawValue]))
            self.drag = drag
            setHovered(nil)
            SidebarEmptyZones.keepPinned(self, drag)
            showDragLayout() // the tile's slot closes on the drag's spring
            SidebarEmptyZones.begin(self, drag)
            // Seed the tile's starting slot so a fast drag past its neighbour ticks on the first move.
            let block = blocks?.key(of: id.rawValue, section: section) ?? section
            if let originIndex = blocks?.sections[block]?.items.firstIndex(where: { $0.id == id }) {
                drag.haptics.update(SidebarDragSlot(target: nil, block: SidebarBlockGap(section: block, index: originIndex), groupSlot: nil, pin: nil, zone: nil))
            }
        }
        updateDrag(windowPoint: event.locationInWindow)
        return true
    }

    /// The base layout of every block for a drag's hit test (its items without the dragged ones).
    func blockBases() -> [String: SidebarRegionLayout] {
        guard let blocks else { return [:] }
        var bases: [String: SidebarRegionLayout] = [:]
        for id in blocks.sections.keys {
            if let content = blockContent(id, includeGap: false) { bases[id] = SidebarRegionView.layout(of: content, width: bounds.width) }
        }
        return bases
    }

    /// The base y of a display y while a block's gap is open: rows below the
    /// block were pushed down by the gap; a point in the gap's part of the
    /// block hits the block's last base line.
    func baseY(displayY y: CGFloat, blockGap: SidebarBlockGap?, bases: [String: SidebarRegionLayout]) -> CGFloat {
        guard let gap = blockGap, let row = displayed.row(for: .block(gap.section)), let base = bases[gap.section]?.height else { return y }
        if y >= row.maxY { return y - (row.height - base) }
        return y >= row.y + base ? row.y + base - 1 : y
    }

    /// The gap `target` opens among section `section`'s items (without the moved ones): in the block that draws the
    /// item the target names, at its place there. A band cut into runs (`SidebarBandRuns`) has a block per run: a
    /// target right after the group a run follows is that run's first place.
    func blockGap(_ target: SidebarDocTarget, section: String, moving: [String]) -> SidebarBlockGap {
        var key = section
        if let band = blocks?.bands[section] {
            if let named = target.before ?? target.after, let run = band.run(of: named) {
                key = run.key
            } else if target.before == nil, let group = target.after, let run = band.runs.first(where: { $0.after == group }) {
                key = run.key
            }
        }
        return SidebarBlockGap(section: key, index: blockIndex(target, section: key, moving: moving))
    }

    /// The index among block `id`'s items (without the moved ones) where `target` puts them.
    func blockIndex(_ target: SidebarDocTarget, section id: String, moving: [String]) -> Int {
        let items = (blocks?.sections[id]?.items ?? []).map(\.id.rawValue).filter { !moving.contains($0) }
        if let before = target.before, let index = items.firstIndex(of: before) { return index }
        if let after = target.after, let index = items.firstIndex(of: after) { return index + 1 }
        return min(max(0, target.index ?? 0), items.count)
    }
}

extension SidebarListViewComponents {
    /// Where a dropped card settles: the block's gap, the list's gap (a tile
    /// dropped among rows), else its own rows at the slot (nil: `land` finds them).
    func settleFrame(_ drag: SidebarListDrag) -> NSRect? {
        // A group lands at its cut height in its slot; it grows to the whole group when the model shows it.
        if let frame = groupSlotFrame(drag) { return frame }
        if let gap = drag.blockTarget {
            // A card that keeps its own shape over a block (a group) is not a tile: the
            // model draws it as rows, not in the slot. It holds where it is until the model shows it (no flight
            // toward a tile's shape and back; ptr8 group-into-pinned).
            guard drag.morphs || drag.tileSource != nil else { return drag.lift.frame }
            return blockSlotFrame(gap) ?? blockGapFrame(gap)
        }
        if drag.tileSource != nil, let y = displayed.gapY, displayed.gapHeight > 0 {
            return NSRect(x: inset, y: y, width: indentWidth, height: displayed.gapHeight)
        }
        return nil
    }
}
