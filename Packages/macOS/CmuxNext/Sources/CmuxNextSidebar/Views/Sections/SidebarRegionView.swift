import AppKit
import CmuxNextDesign
import CmuxVisibleRows
import QuartzCore

/// One pinned region (top or bottom) of the sidebar: the item sections of
/// that region, drawn in the current look variant. It sizes to its content;
/// `SidebarView` puts it in a scroll view capped by the region's share.
final class SidebarRegionView: NSView {
    struct Content: Equatable {
        var sections: [LayoutSection]
        var infos: [LayoutItemID: SidebarItemInfo]
        var collapsed: Set<LayoutSectionID>
        var look: SectionsLookVariant
        var metrics: SidebarRegionMetrics
        /// `appearance.borders`: lines, or the tonal step under none.
        var drawsLines: Bool
        /// Content height of each shown app section (none: draws nothing).
        var appHeights: [LayoutSectionID: CGFloat] = [:]
        /// The label font's size (`SidebarStyle.titleFont`): label widths are measured with it.
        var fontSize: CGFloat = 0; var busyUnreadMark: SidebarBusyUnreadMark = .blueDot
    }

    let region: SidebarRegion
    /// The items this region configured, placed and read (the visible-rows contract, `SidebarRegionView+Items`).
    let listWork = ListWorkMeter()
    var onActivate: ((LayoutItemID) -> Void)?
    /// An item's trailing control was pressed.
    var onActivateWithModifiers: ((LayoutItemID, NSEvent.ModifierFlags) -> Void)?
    var onToggleSection: ((LayoutSectionID) -> Void)?
    /// A drag dropped `subject`: the shown sections in their new order (R77).
    var onReorder: ((SidebarRegionDragSubject, [LayoutSection]) -> Void)?
    /// An app section dropped in another pinned band. The host forwards the
    /// document's move; nil clears its drop outline.
    var sectionDropTarget: ((LayoutSectionID, NSPoint?) -> SidebarLayoutOp?)?
    var onSectionDrop: ((SidebarLayoutOp) -> Void)?
    /// Whether a window point is over the workspace list (a workspace tile
    /// dropped there unpins); nil point ends the drag. The sidebar outlines the list.
    var dropToListProbe: ((NSPoint?) -> Bool)?
    /// A workspace item was dropped on the list.
    var onDropToList: ((LayoutItemID) -> Void)?
    /// The older path's drag out (the list's `removesOnDragOut` and `onDragOutRemove`): an item released beside the sidebar comes off it.
    var removesOnDragOut: ((String) -> Bool)?
    var onDragOutRemove: ((String) -> Void)?
    /// The list this region draws one section in (the sidebar document's
    /// one renderer, `SidebarBlockRowView`): its item drags are the list's.
    weak var docList: SidebarListView?
    /// The rect, in this region's coordinates, whose items get views (the list's realization rect for a list block, the band's
    /// shown rect for a band, `realizesItems(in:)`); `.null` for none. Nil draws every item (the footer, a region on its own).
    var itemWindow: (() -> NSRect?)?
    /// The item whose press the list's drag holds (it stays in the window, hidden, until the release).
    var docPressedItem: LayoutItemID?
    /// A press the list's drag ended early (a cancel): it drags nothing more until its release.
    var docSpentPress: LayoutItemID?
    var contextMenuProvider: ((SidebarContextTarget) -> NSMenu?)?
    /// The App's Pin/Unpin Workspace (`SidebarModel.workspacePin`, `workspaceSetPinned`) for a band region; a list block reads its list's.
    var workspacePin: (() -> (isPinned: (WorkspaceID) -> Bool?, toggle: (WorkspaceID) -> Void)?)?
    var workspaceSetPinned: (() -> ((WorkspaceID, Bool) -> Void)?)?
    /// The App's Close Workspace for a band region's workspace rows (`SidebarIntent.close`); a list block sends its list's.
    var onCloseWorkspace: ((WorkspaceID) -> Void)?
    private func closeWorkspace(_ id: WorkspaceID) {
        if let model = docList?.model { model.send(.close([id])) } else { onCloseWorkspace?(id) }
    }
    /// The sidebar's edit mode (`SidebarView.isEditingItems`): every item but a client-only one
    /// wiggles and shows its ✕, which asks `onRemoveItem` to take it out.
    var isEditing = false {
        didSet { if isEditing != oldValue { for (id, view) in itemViews { edit(view, id) } } }
    }
    var onRemoveItem: ((LayoutItemID) -> Void)?
    /// A double-click on a pinned workspace's row: rename it in place (the list's one editor).
    var onRenameItem: ((LayoutItemID) -> Void)?
    /// The region's height changed outside its host's layout (a drag's
    /// preview, a landed drop): the host lays its bands out again.
    var onHeightChange: (() -> Void)?
    /// The view of an app section (`SectionContent.app`), from the sidebar's provider.
    var appView: ((LayoutSection) -> NSView?)?
    private(set) var appViews: [LayoutSectionID: NSView] = [:]
    /// App rows in the last applied layout, including rows whose provider had no view.
    private var appRowIDs = Set<LayoutSectionID>()
    /// The band's alpha at rest while minimal mode hides it: faded, unless it
    /// holds All chats, whose rows stay and whose header alone fades with the
    /// hover (cx-xub5; only the footer row then hides).
    func restAlpha(hiddenByMode: Bool) -> CGFloat {
        hiddenByMode && !appViews.values.contains(where: { $0 is SidebarHoverRevealing }) ? 0 : 1
    }

    /// The sidebar's hover reveal, passed to app views whose chrome fades with
    /// it (`SidebarHoverRevealing`: the All chats header).
    var chromeRevealed = false {
        didSet {
            guard oldValue != chromeRevealed else { return }
            for view in appViews.values { (view as? SidebarHoverRevealing)?.setHoverRevealed(chromeRevealed) }
        }
    }

    private let ownLayouts = SidebarRegionLayoutMemo() // the layouts a band made; a list block's are its list's
    private(set) var layoutResult = SidebarRegionLayout.empty
    private(set) var content: Content?
    /// The selected top item (`SidebarModel.selectedItem`), drawn active. Kept out of `Content`:
    /// a selection change repaints the old and new item only, never lays the region out
    /// (plans/cmux-next/perf-speed-of-light.md I6).
    var activeItem: LayoutItemID? {
        didSet {
            guard oldValue != activeItem else { return }
            for id in [oldValue, activeItem].compactMap({ $0 }) {
                guard let view = itemViews[id] else { continue }
                view.configure(activeInfo(view.info, id), style: view.style)
            }
        }
    }
    /// The sidebar's multi-selection (`SidebarModel.selection`): a pinned workspace's tile in it draws
    /// the secondary fill a selected list row draws. Only the tiles that joined or left repaint.
    var selectedWorkspaces: Set<WorkspaceID> = [] {
        didSet {
            let changed = oldValue.symmetricDifference(selectedWorkspaces)
            guard !changed.isEmpty else { return }
            for (id, view) in itemViews where view.info.workspace.map(changed.contains) == true {
                view.configure(activeInfo(view.info, id), style: view.style)
            }
        }
    }
    private(set) var itemViews: [LayoutItemID: SidebarItemRowView] = [:]
    private(set) var headerViews: [LayoutSectionID: SidebarSectionHeaderView] = [:]
    /// The drag in progress (R77) and the order the region shows while it
    /// runs and until its card has landed.
    var reorder: SidebarRegionDrag? { didSet { followPointerEnd(from: oldValue) } }
    /// Where a drag's lifted card lives: a view above the band's scroll
    /// view (the sidebar), so the card and its shadow are never clipped to
    /// the band. Nil: the region itself (tests, a region on its own).
    weak var liftHost: NSView?
    /// Items and sections can be dragged to reorder. The footer band's
    /// cannot (SIDEBAR-FOOTER-AND-SPACE-MENU amendment 3: no drag and drop
    /// in the footer row for now).
    var allowsDrag = true
    /// What a right-click on empty space targets: the band's own target for the footer.
    var emptySpaceTarget: SidebarContextTarget = .background
    var reorderSections: [LayoutSection]?
    private var width: CGFloat = 0
    private var animatesFrames = false
    /// Frames go to their place on the drag's additive spring (`springShow`); a new view is placed at once.
    private var springsFrames = false
    /// Card backgrounds by section: a card keeps its layer (and its spring) when sections are added, removed or reordered.
    private var cardLayers: [LayoutSectionID: CALayer] = [:]
    /// Section lines (lines looks), or under `appearance.borders = none`
    /// the tonal step: every other section a shade lighter. By key (the section below a line, or `tone:<section>`).
    private var lineLayers: [String: CALayer] = [:]
    private var drawsLines = true

    init(region: SidebarRegion) {
        self.region = region
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Height the content needs at `width`.
    func update(_ content: Content, width: CGFloat) {
        // `layoutResult` is always the layout of the shown content at `width`
        // (`relayout` keeps it so), so the same inputs need no new layout.
        if content == self.content && width == self.width {
            // The same layout, but an app section's provider may hand a new view (its mount was made again).
            let shown = displayed(content)
            if appViewsReplaced(shown) { apply(shown) }
            return
        }
        SidebarPerfCounters.add(.bandUpdates)
        let shown = displayed(content)
        let result = Self.layout(of: shown, width: width, meter: listWork, memo: docList?.regionLayouts ?? ownLayouts)
        guard content != self.content || result != layoutResult else {
            self.width = width
            if appViewsReplaced(shown) { apply(shown) }
            return
        }
        self.content = content
        self.width = width
        layoutResult = result
        apply(shown)
    }

    /// Lays the shown content out again at `width` when that differs from the width it was
    /// laid out at: a list block's row is resized with the list (a sidebar resize), and its
    /// rows must take the new width, not keep the one they were first laid out at.
    func fit(width: CGFloat) {
        guard width != self.width, let content else { return }
        update(content, width: width)
    }

    /// Shows `content` (a list block, `SidebarBlockRowView`): animated, the
    /// items spring to their new frames, as the list's rows do for a gap.
    func show(_ content: Content, width: CGFloat, animated: Bool) {
        guard animated, self.content != nil, content != self.content || width != self.width else { return update(content, width: width) }
        self.content = content
        self.width = width
        relayout(animated: true)
    }

    /// Shows `content` with every item, header, card and line on the drag's
    /// one additive spring (`SidebarDragSpring`): a drag's gap opens and
    /// closes, a drop adopts its slot, with no re-layout jump. The height
    /// change does not call `onHeightChange`: the list moves the rows below
    /// with the same spring.
    func springShow(_ content: Content, width: CGFloat) {
        guard self.content != nil else { return update(content, width: width) }
        guard content != self.content || width != self.width else { return }
        self.content = content
        self.width = width
        let shown = displayed(content)
        layoutResult = Self.layout(of: shown, width: width, meter: listWork, memo: docList?.regionLayouts ?? ownLayouts)
        springsFrames = true
        apply(shown)
        springsFrames = false
    }

    /// The lines `layout` draws, each keyed: its separators where `drawsLines` (`appearance.borders`), else, in a
    /// look that separates sections, a tonal step on every other section after Home's (no step under Home,
    /// Lawrence 2026-11-13).
    static func lineFrames(of layout: SidebarRegionLayout, look: SectionsLookVariant, drawsLines: Bool) -> [(key: String, frame: CGRect)] {
        if drawsLines { return zip(layout.separatorKeys, layout.separators).map { (key: $0, frame: $1) } }
        guard look.separatesSections else { return [] }
        return zip(layout.sectionIDs, layout.sectionFrames).filter { $0.0 != SidebarLayoutDocument.topSectionID }.enumerated()
            .filter { $0.offset % 2 == 1 }.map { (key: "tone:" + $0.element.0.rawValue, frame: $0.element.1) }
    }

    /// Lays out the shown order again; animated, every row springs to its frame.
    func relayout(animated: Bool) {
        guard let content else { return }
        let shown = displayed(content)
        let height = layoutResult.height
        layoutResult = Self.layout(of: shown, width: width, meter: listWork, memo: docList?.regionLayouts ?? ownLayouts)
        if layoutResult.height != height { onHeightChange?() }
        guard animated else { return apply(shown) }
        Motion.sidebar.animate(.move, in: self, {
            self.animatesFrames = true
            self.apply(shown)
            self.animatesFrames = false
        }, completion: { [weak self] in
            // The rows ended their move under a possibly still pointer (cx-3wu5).
            PointerHover.refresh(in: self?.window)
        })
    }

    /// Whether a laid-out app row's provider changed, including absent-to-present recovery.
    /// Rows omitted from the layout (collapsed or zero height) need no provider refresh.
    private func appViewsReplaced(_ content: Content) -> Bool {
        guard let appView else { return false }
        return content.sections.contains { section in
            guard section.content == .app, appRowIDs.contains(section.id) else { return false }
            return appView(section) !== appViews[section.id]
        }
    }

    func displayed(_ content: Content) -> Content {
        var shown = content
        if let reorderSections { shown.sections = reorderSections }
        return shown
    }

    /// The layout of `content` at `width` (a list block's height and hit test), from `memo` when it made it already.
    static func layout(of content: Content, width: CGFloat, meter: ListWorkMeter? = nil, memo: SidebarRegionLayoutMemo? = nil) -> SidebarRegionLayout {
        SidebarRegionLayout.make(sections: content.sections, width: width, look: content.look, collapsed: content.collapsed, metrics: content.metrics,
                                 labelWidths: labelWidths(content, width: width, meter: meter), appHeights: content.appHeights, memo: memo)
    }

    /// `new`: the view enters the region in this change (`SidebarRegionEnterMotion`): at its slot at once, fading in
    /// when the change animates; only views already shown move. `fades` false: an entering view shows at once (a drag's gap).
    private func place(_ view: NSView, _ frame: CGRect, new: Bool = false, fades: Bool = true) {
        if springsFrames, !new { return SidebarDragSpring.move(view, to: frame) }
        if new {
            SidebarRegionEnterMotion.enter(view, at: frame, animated: animatesFrames && fades)
            return
        }
        if animatesFrames { view.animator().frame = frame } else { view.frame = frame }
    }

    private func apply(_ content: Content) {
        let sections = Dictionary(content.sections.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        indexItems(content)
        // Only the items near what shows get a view (unvirtualized long lists): a block of 2,000 pinned items makes the
        // screenful the list's realization rect holds, not 2,000. A view kept from before stays within the prune margin.
        let realize = itemWindow?()
        let keep = realize.map { $0.isNull ? $0 : $0.insetBy(dx: 0, dy: -SidebarStyle.pruneMargin) }
        var liveItems = Set<LayoutItemID>(), liveHeaders = Set<LayoutSectionID>(), liveApps = Set<LayoutSectionID>()
        appRowIDs.removeAll(keepingCapacity: true)
        for row in layoutResult.rows {
            switch row.kind {
            case let .header(id):
                guard let section = sections[id] else { continue }
                liveHeaders.insert(id)
                let new = headerViews[id] == nil
                let view = headerViews[id] ?? makeHeader(id)
                view.configure(title: section.title ?? "", collapsed: content.collapsed.contains(id))
                view.trailingTrim = SidebarRegionLayout.itemTrailingTrim(section, look: content.look, metrics: content.metrics)
                view.setAccessibilityIdentifier("cmux.sidebar.region.\(id.rawValue)")
                place(view, row.frame, new: new)
            case let .app(id):
                appRowIDs.insert(id)
                // The provider's view now, not the first one drawn: a section mounted again gets a new
                // view, and the old one is the dead mount's (its error, a "removed" app).
                // A provider with no view now (its app was uninstalled or never existed here) draws nothing:
                // never the dead mount's view kept from before, whose card says "no such app" (Leo 2026-12-07:
                // "no such app ... what the hell!?"). Only a region with no provider keeps what it drew.
                guard let section = sections[id], let view = appView.map({ $0(section) }) ?? appViews[id] else { continue }
                if let drawn = appViews[id], drawn !== view { drawn.removeFromSuperview() }
                liveApps.insert(id)
                let new = view.superview !== self
                if view.superview !== self {
                    addSubview(view)
                    (view as? SidebarHoverRevealing)?.setHoverRevealed(chromeRevealed)
                }
                appViews[id] = view
                place(view, row.frame, new: new)
            case let .item(id, sectionID), let .tile(id, sectionID), let .chip(id, sectionID):
                if let realize, let keep, !mustRealize(id), !row.frame.intersects(itemViews[id] == nil ? realize : keep) { continue }
                guard let section = sections[sectionID], showItem(row, id, section, content) else { continue }
                liveItems.insert(id)
            }
        }
        // A dragged item's view owns the press (AppKit sends it the drags
        // and the release): it stays, hidden, while a preview leaves it out.
        var pressed = Set((reorder?.hidden ?? []).map(ObjectIdentifier.init))
        // A list block's tile the list's drag lifted: it holds the press, so it stays (hidden) until the release.
        if let id = docPressedItem, let view = itemViews[id], !liveItems.contains(id) {
            pressed.insert(ObjectIdentifier(view))
            view.alphaValue = 0
        }
        for (id, view) in itemViews where !liveItems.contains(id) && !pressed.contains(ObjectIdentifier(view)) {
            view.removeFromSuperview()
            itemViews[id] = nil
        }
        for (id, view) in appViews where !liveApps.contains(id) {
            view.removeFromSuperview()
            appViews[id] = nil
        }
        for (id, view) in headerViews where !liveHeaders.contains(id) {
            view.removeFromSuperview()
            headerViews[id] = nil
        }
        // Rows reflowed under a possibly still pointer (cx-3wu5).
        PointerHover.refresh(in: window)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Cards and lines are matched by section, not by position: a section added above another
        // keeps that one's card on its spring instead of moving a neighbour's card into its place.
        let cards = Dictionary(zip(layoutResult.cardSections, layoutResult.cards), uniquingKeysWith: { a, _ in a })
        for (id, card) in cardLayers where cards[id] == nil {
            card.removeFromSuperlayer()
            cardLayers[id] = nil
        }
        for (id, frame) in cards {
            if let card = cardLayers[id] {
                if springsFrames { SidebarDragSpring.move(card, to: frame) } else { card.frame = frame }
                continue
            }
            let card = CALayer()
            card.cornerCurve = .continuous
            card.cornerRadius = Metrics.cornerRadius(nestedIn: SidebarStyle.rowCornerRadius, inset: -Metrics.space1)
            layer?.insertSublayer(card, at: 0)
            card.frame = frame
            cardLayers[id] = card
        }
        drawsLines = Borders.drawsLines
        let lineFrames = Self.lineFrames(of: layoutResult, look: content.look, drawsLines: drawsLines).map { ($0.key, $0.frame) }
        let lines = Dictionary(lineFrames, uniquingKeysWith: { a, _ in a })
        for (key, line) in lineLayers where lines[key] == nil {
            line.removeFromSuperlayer()
            lineLayers[key] = nil
        }
        for (key, frame) in lines {
            if let line = lineLayers[key] {
                if springsFrames { SidebarDragSpring.move(line, to: frame) } else { line.frame = frame }
                continue
            }
            let line = CALayer()
            layer?.insertSublayer(line, at: 0)
            line.frame = frame
            lineLayers[key] = line
        }
        CATransaction.commit()
        needsDisplay = true
    }

    // MARK: - Item realization (unvirtualized long lists)

    /// Item `id`'s row in `layoutResult`, by index; set with the layout each apply draws.
    private var itemRowIndex: [LayoutItemID: Int] = [:]
    /// Every shown item by id, for the apply that drew `layoutResult` (a lookup per drawn item, not a scan of its section).
    private var itemIndex: [LayoutItemID: (item: LayoutItem, section: LayoutSectionID)] = [:]
    /// The tallest row in `layoutResult`: how far above a rect a row can start and still reach into it.
    private var tallestRow: CGFloat = 0

    private func indexItems(_ content: Content) {
        itemIndex.removeAll(keepingCapacity: true)
        for section in content.sections {
            for item in section.items where itemIndex[item.id] == nil { itemIndex[item.id] = (item, section.id) }
        }
        itemRowIndex.removeAll(keepingCapacity: true)
        listWork.walked(itemIndex.count + layoutResult.rows.count) // the layout and this index read every item
        tallestRow = 0
        for (index, row) in layoutResult.rows.enumerated() {
            tallestRow = max(tallestRow, row.frame.height)
            switch row.kind {
            case let .item(id, _), let .tile(id, _), let .chip(id, _): itemRowIndex[id] = index
            default: break
            }
        }
    }

    /// An item that keeps its view wherever it is: a drag's gap, the item a press or a drag holds, the focused item, and the pinned row
    /// a rename is editing (as the list keeps a renamed row's view, `pruneOffscreen`).
    private func mustRealize(_ id: LayoutItemID) -> Bool {
        if id == SidebarListBlocks.gapID || id == docPressedItem { return true }
        guard let view = itemViews[id] else { return false }
        if window?.firstResponder === view { return true }
        return reorder?.hidden.contains(where: { $0 === view }) == true || docList?.inlineRename.session?.pinnedRow === view
    }

    /// Makes or updates item `id`'s view at `row`; false when its section no longer holds it.
    func showItem(_ row: SidebarRegionRow, _ id: LayoutItemID, _ section: LayoutSection, _ content: Content) -> Bool {
        guard let item = itemIndex[id]?.item else { return false }
        let new = itemViews[id] == nil
        let view = itemViews[id] ?? makeItem(id)
        let style: SidebarItemRowView.Style = switch row.kind {
        // An icon-only built-in item (the account, an icon-only Settings)
        // has no fill until hover in every arrangement (Lawrence
        // 2026-10-05: "account icon should not have bg unless i hover").
        case .tile:
            switch SectionFlow.mode(section, look: content.look) {
            case .tiles?: .favorite
            case .grid?: item.ref.builtIn != nil ? .icon : .tile
            default: .icon
            }
        case .chip: .chip
        default: section.look == .builtIn ? .builtIn : .list
        }
        // Every pinned workspace row leads with its pin (#63247, #64286; earlier #42431, #49583, #56146): pinning showed
        // no mark once #52050 turned this off, so a pinned row read as any other (Lawrence 2026-11-28: "i dont see pinned
        // icon for pinned workspaces anymore"). Its close x and regular menu stay (#52050).
        var info = activeInfo(content.infos[id] ?? .fallback(for: item), id)
        info.leadingPin = !style.isIconOnly && style != .chip && section.id == SidebarLayoutDocument.pinnedSectionID
            && item.ref.kind == LayoutItemRef.workspaceKind
        // A pinned row leads with its pin whatever its shown tab is (msg 40501): a tab's favicon is not the workspace's icon.
        if info.leadingPin { info = info.droppingShownTabIcon() }
        if new || info != view.info || style != view.style { listWork.configured() }
        view.configure(info, style: style)
        listWork.laidOut()
        view.setAccessibilityIdentifier("cmux.sidebar.item.\(id.rawValue)")
        view.activatesOnPress = item.ref.activatesOnPress
        view.isMovable = item.isMovable // Home's press never drags (`LayoutItem.isMovable`)
        place(view, row.frame, new: new, fades: id != SidebarListBlocks.gapID)
        if id == SidebarListBlocks.gapID { view.alphaValue = 0 } // a drag's gap: the slot the others make way for
        edit(view, id)
        return true
    }

    /// After a scroll: views for the items that came near the shown rect, and none for the ones far past it. Visits only
    /// the rows the rect reaches (binary search by y) and the views made, so a scroll costs the same over 50 items as
    /// over 2,000. A region that draws every item (`itemWindow` nil: the footer, a region on its own) does nothing.
    func realizeItems() {
        guard let realize = itemWindow?(), let content else { return }
        let shown = displayed(content)
        let keep = realize.isNull ? realize : realize.insetBy(dx: 0, dy: -SidebarStyle.pruneMargin)
        for (id, view) in itemViews where !mustRealize(id) {
            guard let index = itemRowIndex[id], layoutResult.rows[index].frame.intersects(keep) else {
                view.removeFromSuperview()
                itemViews[id] = nil
                continue
            }
        }
        guard !realize.isNull else { return }
        let rows = layoutResult.rows
        // Rows go down the region (each row's minY at or below the one before it): the ones that can reach the rect, by
        // the pure span search (`RowSpans.reaching`, tested on any platform), O(log n) rows read.
        var reads = 0
        let reach = RowSpans.reaching(minY: Double(realize.minY), maxY: Double(realize.maxY), tallest: Double(tallestRow),
                                      count: rows.count, reads: &reads) { Double(rows[$0].frame.minY) }
        let sections = Dictionary(shown.sections.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for row in rows[reach] {
            switch row.kind {
            case let .item(id, sectionID), let .tile(id, sectionID), let .chip(id, sectionID):
                guard itemViews[id] == nil, row.frame.intersects(realize), let section = sections[sectionID] else { continue }
                _ = showItem(row, id, section, shown)
            default: continue
            }
        }
    }

    private func makeItem(_ id: LayoutItemID) -> SidebarItemRowView {
        let view = SidebarItemRowView()
        view.onPressWithModifiers = { [weak self] flags in
            if let onActivateWithModifiers = self?.onActivateWithModifiers {
                onActivateWithModifiers(id, flags)
            } else {
                self?.onActivate?(id)
            }
        }
        view.onPressBegan = { [weak self] in
            self?.endStaleDrag()
            // A press on another row ends a rename in progress, as a press on the list's rows does.
            if let rename = self?.docList?.inlineRename, rename.isActive { rename.end(commit: true) }
        }
        addSubview(view)
        itemViews[id] = view
        // A client-only item (What's New) only opens: no drag, no menu.
        guard !id.isTransient else { return view }
        view.onDragged = { [weak self] start, event in self?.dragMoved(.item(id), from: start, event) ?? false }
        view.onDragEnded = { [weak self] point in self?.finishDrag(at: point) }
        view.onRemove = { [weak self] in self?.onRemoveItem?(id) }
        view.onRename = { [weak self] in self?.onRenameItem?(id) }
        view.onContextMenu = { [weak self] event, view in
            guard let menu = self?.contextMenuProvider?(.layoutItem(id)) else { return }
            NSMenu.popUpContextMenu(menu.withoutSystemItems(), with: event, for: view)
        }
        // A workspace tile's hover controls are its list row's (Leo 2026-11-23, ask c-b5d3e0efb6: "no good reason for
        // these limitations"): the ✕ closes the workspace, as the row's does.
        view.onClose = { [weak self, weak view] in
            guard let workspace = view?.info.workspace else { return }
            self?.closeWorkspace(workspace)
        }
        // The ⋮ opens the workspace's own menu, the one its list row's ⋮ opens, under itself (a regular chat's menu;
        // its Pin row reads Unpin while it is pinned). Another item's ⋮ keeps its item menu.
        view.onMore = { [weak self, weak view] in
            guard let view, let button = view.hoverMore else { return }
            guard let menu = self?.contextMenuProvider?(view.moreMenuTarget(item: id)) else { return }
            view.showsMenu = true
            defer { view.showsMenu = false }
            _ = menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.isFlipped ? button.bounds.maxY : 0), in: button)
        }
        // A pinned workspace tile's hover Unpin runs the same Pin/Unpin Workspace as its menu (David Beyer 2026-11-20).
        view.isPinned = { [weak self, weak view] in
            guard let workspace = view?.info.workspace, let pin = self?.pinHook else { return nil }
            return pin.isPinned(workspace)
        }
        // Its pin (`SidebarPinToggle`) and hover Unpin only unpin (Leo 2026-11-29: "you cant unpin right now").
        view.onUnpin = { [weak self, weak view] in
            guard let workspace = view?.info.workspace else { return }
            self?.unpin(workspace)
        }
        return view
    }

    private func makeHeader(_ id: LayoutSectionID) -> SidebarSectionHeaderView {
        let view = SidebarSectionHeaderView()
        view.onPress = { [weak self] in self?.onToggleSection?(id) }
        view.onDragged = { [weak self] start, event in self?.dragMoved(.section(id), from: start, event) ?? false }
        view.onDragEnded = { [weak self] point in self?.finishDrag(at: point) }
        view.onContextMenu = { [weak self] event, view in
            guard let menu = self?.contextMenuProvider?(.layoutSection(id)) else { return }
            NSMenu.popUpContextMenu(menu.withoutSystemItems(), with: event, for: view)
        }
        addSubview(view)
        headerViews[id] = view
        return view
    }

    nonisolated override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        performWithTheme {
            // A tiles card takes the next tonal step so it reads as its own
            // shelf above the session list, not one more card.
            let tiled = Set(layoutResult.tiledCards.compactMap { layoutResult.cardSections.indices.contains($0) ? layoutResult.cardSections[$0] : nil })
            for (id, card) in cardLayers {
                let fill = tiled.contains(id) ? Palette.selectionFill : Palette.hoverFill
                card.backgroundColor = fill.cgColor
            }
            let lineColor = drawsLines ? Palette.separator : Palette.hoverFill.withAlphaComponent(Palette.hoverFill.alphaComponent * 0.6)
            for line in lineLayers.values { line.backgroundColor = lineColor.cgColor }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        NSMenu.withoutSystemItems(contextMenuProvider?(emptySpaceTarget))
    }

    /// `info` drawn active when `id` is the selected item, and as part of the multi-selection when its workspace is.
    private func activeInfo(_ info: SidebarItemInfo, _ id: LayoutItemID) -> SidebarItemInfo {
        var info = info
        info.isActive = id == activeItem
        info.isSecondarySelected = !info.isActive && info.workspace.map(selectedWorkspaces.contains) == true
        return info
    }

    /// The item view for `id` (tests, hover cards).
    func itemView(_ id: LayoutItemID) -> SidebarItemRowView? { itemViews[id] }
}
