import AppKit
import CmuxNextDesign
import CmuxVisibleRows
import Foundation

/// The session tree's chat history blocks in the list (`SidebarChatHistoryState`): Pinned above the
/// workspaces, Earlier under them, each at the place the layout leaves for it
/// (`SidebarLayout.pinnedChatsY`, `earlierChatsY`). They scroll with the rows and move with them.
/// Drawn natively in AppKit (`SidebarChatHistoryHost`) with visible-row virtualization.
@MainActor
final class SidebarChatHistoryViews {
    let pinned: SidebarChatHistoryHost
    let earlier: SidebarChatHistoryHost
    /// Optional per-list override (`.some(nil)` hides shared history in non-history playground sidebars;
    /// `.some(state)` renders sample Pinned & Earlier rows without mutating `SidebarChatHistory.shared`).
    var override: SidebarChatHistoryState??

    init() {
        pinned = SidebarChatHistoryHost(part: .pinned)
        earlier = SidebarChatHistoryHost(part: .earlier)
    }

    var all: [SidebarChatHistoryHost] { [pinned, earlier] }

    /// The active state for this list: the explicit override when set, otherwise `SidebarChatHistory.shared.state`.
    var resolvedState: SidebarChatHistoryState? {
        if let override { return override }
        return SidebarChatHistory.shared.state
    }

    /// Wires local Earlier fold / Show More handlers when `override` is active.
    func bindOverride(_ state: SidebarChatHistoryState?, reload: @escaping @MainActor () -> Void) {
        override = .some(state)
        for host in all {
            host.onToggleEarlier = { [weak self] in
                if case .some(var current?) = self?.override {
                    current.earlierFolded.toggle()
                    self?.override = .some(current)
                    reload()
                }
            }
            host.onShowMore = { [weak self] in
                if case .some(var current?) = self?.override {
                    current.loading.toggle()
                    self?.override = .some(current)
                    reload()
                }
            }
        }
    }

    /// Shows `state` at `layout`'s places in `list`. When `animated`, returns each shown block with its frame for the
    /// caller to move on the rows' render-server spring in the rows' own transaction (`RowMotion.animate`), an
    /// unmoved block too (with movement off its earlier spring comes off); without motion the blocks land here.
    @discardableResult
    func place(_ layout: SidebarLayout, state: SidebarChatHistoryState?, metrics: SidebarLayoutMetrics, in list: SidebarListView,
               animated: Bool) -> [(NSView, NSRect)] {
        // As wide as a row (`SidebarListView.frame(for:)`), following the list's width.
        func frame(_ y: CGFloat, _ height: CGFloat) -> NSRect {
            NSRect(x: list.inset, y: y, width: max(0, list.bounds.width - list.inset * 2), height: height)
        }
        let frames: [(SidebarChatHistoryHost, NSRect?)] = [
            (pinned, layout.pinnedChatsY.map { frame($0, state?.pinnedHeight(metrics) ?? 0) }),
            (earlier, layout.earlierChatsY.map { frame($0, state?.earlierHeight(metrics) ?? 0) })
        ]
        var moves: [(NSView, NSRect)] = []
        for (view, frame) in frames {
            guard let state, let frame else {
                view.isHidden = true
                continue
            }
            if view.superview !== list {
                view.autoresizingMask = [.width]
                list.addSubview(view, positioned: .above, relativeTo: list.decorations)
            }
            view.show(state, metrics: metrics, width: frame.width)
            if view.isHidden || !animated {
                // In one step: a spring an earlier move left on the block comes off with it.
                SidebarDragSpring.stop([view])
                Motion.withoutAnimation { view.frame = frame }
                view.isHidden = false
            } else {
                moves.append((view, frame))
            }
        }
        return moves
    }

    /// Moves both blocks with the rows and the scroll offset (the list's viewport anchor step).
    func shift(by dy: CGFloat) {
        Motion.withoutAnimation { for view in all where !view.isHidden { view.frame.origin.y += dy } }
    }

    /// The list scrolled (`SidebarListView.realizeVisibleRows`): each shown block updates its visible rows.
    func followScroll() {
        for view in all where !view.isHidden { view.realizeVisibleRows() }
    }
}

/// One native chat history block in the list (Pinned or Earlier): a section header, virtualized
/// chat rows (only rows intersecting the visible rect plus overscan are realized), and an optional
/// Show More / Loading tail row. Zero web views.
final class SidebarChatHistoryHost: NSView {
    enum Part: String { case pinned, earlier }

    let part: Part
    /// Where the block's clicks go (tests swap in their own).
    var history: SidebarChatHistory = .shared
    private(set) var block: SidebarChatHistoryBlock?
    private(set) var revision = 0
    /// The block's work for the visible-rows contract: one `configured` per realized row configured.
    let listWork = ListWorkMeter()

    let headerView = SidebarChatHistoryHeaderView()
    let tailView = SidebarChatHistoryTailView()
    private(set) var realizedRows: [Int: SidebarChatHistoryRowView] = [:]
    private var recycledRows: [SidebarChatHistoryRowView] = []
    private var lastVisibleRange: Range<Int>?

    /// Row views currently realized and shown in the visible window (visible-rows contract).
    var rowViewsAlive: Int { realizedRows.count }

    init(part: Part) {
        self.part = part
        super.init(frame: .zero)
        wantsLayer = true
        isHidden = true
        setAccessibilityElement(false)
        headerView.onFold = { [weak self] in self?.fold() }
        tailView.onMore = { [weak self] in self?.showMore() }
        tailView.isHidden = true
        addSubview(headerView)
        addSubview(tailView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    nonisolated override var isFlipped: Bool { true }

    /// A press that reaches the host itself starts no press or marquee in the list under it.
    override func mouseDown(with event: NSEvent) {}

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        realizeVisibleRows()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        if widthChanged { layoutHeaderAndTail() }
        realizeVisibleRows()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        realizeVisibleRows()
    }

    override func viewDidHide() {
        super.viewDidHide()
        recycleAllRows()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        realizeVisibleRows()
    }

    /// Shows `state`'s block at `metrics` for a block `width` points wide.
    func show(_ state: SidebarChatHistoryState, metrics: SidebarLayoutMetrics, width _: CGFloat) {
        let next = performWithTheme { SidebarChatHistoryBlock(part: part, state: state, metrics: metrics, now: Date()) }
        guard next != block else { return }
        block = next
        revision += 1
        let title = part == .pinned ? Strings.pinned : Strings.chatHistoryEarlier
        headerView.configure(title: title, foldable: part == .earlier, folded: next.folded)
        if let tail = next.tail {
            tailView.configure(tail)
            tailView.isHidden = false
        } else {
            tailView.isHidden = true
        }
        layoutHeaderAndTail()
        realizeVisibleRows(forceReconcile: true)
    }

    private func layoutHeaderAndTail() {
        guard let block else { return }
        let w = bounds.width
        headerView.frame = NSRect(x: 0, y: 0, width: w, height: block.headerHeight)
        if block.tail != nil {
            let tailY = block.headerHeight + CGFloat(block.rows.count) * block.stride
            tailView.frame = NSRect(x: 0, y: tailY, width: w, height: block.rowHeight)
        }
    }

    /// Computes the index range of rows intersecting the visible rect (with overscan) when inside a
    /// scroll view, or all rows when unattached in unit tests.
    private func visibleRowRange(for block: SidebarChatHistoryBlock) -> Range<Int> {
        guard !block.folded, !block.rows.isEmpty, block.stride > 0 else { return 0..<0 }
        guard enclosingScrollView != nil else { return 0..<block.rows.count }
        guard !isHiddenOrHasHiddenAncestor else { return 0..<0 }
        let visible = visibleRect
        guard !visible.isEmpty else { return 0..<0 }
        let overscan = SidebarStyle.overscan
        let minY = visible.minY - overscan - block.headerHeight
        let maxY = visible.maxY + overscan - block.headerHeight
        let start = max(0, Int(floor(minY / block.stride)))
        let end = min(block.rows.count, max(start, Int(ceil(maxY / block.stride))))
        return start..<end
    }

    /// Realizes only rows in the visible window and recycles rows that scrolled out.
    func realizeVisibleRows(forceReconcile: Bool = false) {
        guard let block else {
            recycleAllRows()
            return
        }
        let range = visibleRowRange(for: block)
        let w = bounds.width
        if !forceReconcile, range == lastVisibleRange {
            for (index, view) in realizedRows {
                let target = rowFrame(index: index, block: block, width: w)
                if view.frame != target { view.frame = target }
            }
            return
        }
        lastVisibleRange = range

        for index in Array(realizedRows.keys) where !range.contains(index) {
            if let view = realizedRows.removeValue(forKey: index) {
                view.resetForReuse()
                view.isHidden = true
                recycledRows.append(view)
            }
        }

        let quiet = part == .earlier
        for index in range {
            let item = block.rows[index]
            let frame = rowFrame(index: index, block: block, width: w)
            if let existing = realizedRows[index] {
                if existing.frame != frame { existing.frame = frame }
                if existing.row != item {
                    existing.configure(item, quiet: quiet)
                    listWork.configured()
                } else if forceReconcile {
                    existing.refreshAppearance()
                }
            } else {
                let view = dequeueRow()
                view.frame = frame
                view.configure(item, quiet: quiet)
                view.isHidden = false
                realizedRows[index] = view
                listWork.configured()
            }
        }
    }

    private func rowFrame(index: Int, block: SidebarChatHistoryBlock, width: CGFloat) -> NSRect {
        NSRect(x: 0, y: block.headerHeight + CGFloat(index) * block.stride, width: width, height: block.rowHeight)
    }

    private func dequeueRow() -> SidebarChatHistoryRowView {
        if let reused = recycledRows.popLast() { return reused }
        let row = SidebarChatHistoryRowView()
        row.onOpen = { [weak self] chat in self?.open(chat) }
        row.onMenu = { [weak self] chat in self?.contextMenu(for: chat) }
        addSubview(row)
        return row
    }

    private func recycleAllRows() {
        lastVisibleRange = nil
        for (_, view) in realizedRows {
            view.resetForReuse()
            view.isHidden = true
            recycledRows.append(view)
        }
        realizedRows.removeAll()
    }

    func open(_ chat: String) {
        guard block?.rows.contains(where: { $0.id == chat }) == true else { return }
        history.open(chat)
    }

    var onToggleEarlier: (() -> Void)?
    var onShowMore: (() -> Void)?

    func fold() {
        guard part == .earlier else { return }
        if let onToggleEarlier { onToggleEarlier() } else { history.toggleEarlier() }
    }

    func showMore() {
        guard part == .earlier, block?.tail == .more else { return }
        if let onShowMore { onShowMore() } else { history.showMore() }
    }

    /// `chat`'s right-click menu: the registry's Pin or Unpin Chat row, named for what it does to this chat; nil
    /// without one or with no rows.
    func contextMenu(for chat: String) -> NSMenu? {
        guard let menu = history.makeMenu?(chat), !menu.items.isEmpty else { return nil }
        let title = history.isPinned(chat) ? Strings.chatHistoryUnpin : Strings.chatHistoryPin
        if let item = menu.items.first(where: { !$0.isSeparatorItem }) { item.title = title }
        return menu
    }
}
