import AppKit
import CmuxNextDesign

/// Selectable inner tabs embedded in the workspace's rich preview, on the card's grid (Lawrence msg 19245):
/// each row's icon on the card's icon column, its text on the card's text column, every row one pitch
/// apart. The rows reach `WorkspaceTabHoverCardRow.fillOutset` past this view's edges (their hover fill),
/// so this view takes hits there too. Every tab is listed: `rowLimit` rows and one more show without
/// scrolling, a longer list shows `rowLimit` and a half rows and scrolls in place (Leo 2026-11-01: "the
/// show 1 more is reallly bad when it's this small like you need to be able to scroll through them").
@MainActor
final class WorkspaceTabHoverCardView: NSView, HoverCardInteractiveBody, HoverCardTextReporting {
    let style: WorkspaceTabHoverCardStyle
    /// The list, reaching `fillOutset` past this view's edges.
    private let container = WorkspaceTabHoverDocument()
    private let scrollView = OverlayScrollView()
    private let document = WorkspaceTabHoverDocument()
    private(set) var rowViews: [WorkspaceTabHoverCardRow] = []
    /// The kind groups' labels (`style.groupsByKind`), reused.
    private var groupLabels: [ChromeLabel] = []
    /// The tabs in the order the list shows them (grouped by kind when the style groups).
    private var tabs: [SidebarTab] = []
    private var workspace = ""
    private var now = Date()
    /// The workspace's machine, which agent chat and terminal rows name (`WorkspaceTabHoverCardLine.machineText`).
    private var machine: SidebarMachine?
    private var selectedIndex = 0
    private var showsKeyboardSelection = false
    private var hoveredRowIndex: Int?
    private var isReconfiguringRows = false
    private var hoveredTabID: TabID?
    var onSelect: ((TabID) -> Void)?
    /// The tab row currently hovered by pointer or highlighted by keyboard (nil when none).
    var onHoverTab: ((TabID?) -> Void)?
    /// A row's ✕ was pressed: close that tab. Nil shows no ✕.
    var onClose: ((TabID) -> Void)? { didSet { rowViews.forEach(wireClose) } }

    var reportedLines: [String] { rowViews.prefix(tabs.count).map(\.reportedLine) }
    /// The list's scroll view, so a test can show the legacy scrollers a mouse or the "always" setting shows.
    var listScrollView: NSScrollView { scrollView }
    override var isFlipped: Bool { true }

    init(style: WorkspaceTabHoverCardStyle = .standard) {
        self.style = style
        super.init(frame: .zero)
        isHidden = true
        scrollView.documentView = document
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false // set in `layout` when the list scrolls
        scrollView.verticalScrollElasticity = .none
        SystemScrollers.followThin(scrollView)
        container.addSubview(scrollView)
        addSubview(container)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(title: String, tabs: [SidebarTab], now: Date = Date(), machine: SidebarMachine? = nil) {
        let ordered = style.groupsByKind ? Self.grouped(tabs) : tabs
        let workspaceChanged = workspace != title
        let idsChanged = self.tabs.count != ordered.count || zip(self.tabs, ordered).contains { $0.id != $1.id }
        let changed = workspaceChanged || idsChanged
        let selected = self.tabs.indices.contains(selectedIndex) ? self.tabs[selectedIndex].id : nil
        if changed { showsKeyboardSelection = false }
        let retainedHoverIndex = workspaceChanged ? nil : hoveredRowIndex
        if workspaceChanged {
            hoveredRowIndex = nil
            isReconfiguringRows = true
            for row in rowViews { row.isHovered = false }
            isReconfiguringRows = false
        }
        workspace = title
        self.tabs = ordered
        self.now = now
        self.machine = machine
        isHidden = tabs.isEmpty
        selectedIndex = selected.flatMap { id in ordered.firstIndex { $0.id == id } } ?? 0
        isReconfiguringRows = true
        updateRows()
        if let index = retainedHoverIndex, index < tabs.count, index < rowViews.count {
            rowViews[index].isHovered = true
            hoveredRowIndex = index
        } else {
            hoveredRowIndex = nil
        }
        isReconfiguringRows = false
        syncHoverTab()
        if changed { scrollView.contentView.scroll(to: .zero) }
    }

    /// Clears hover/keyboard prewarm state when the card hides or deactivates.
    func clearHoverPrewarm() {
        hoveredRowIndex = nil
        showsKeyboardSelection = false
        isReconfiguringRows = true
        for row in rowViews { row.isHovered = false }
        isReconfiguringRows = false
        syncHoverTab()
    }

    private func syncHoverTab() {
        let next: TabID? = if let index = hoveredRowIndex, tabs.indices.contains(index) {
            tabs[index].id
        } else if showsKeyboardSelection, tabs.indices.contains(selectedIndex) {
            tabs[selectedIndex].id
        } else {
            nil
        }
        guard next != hoveredTabID else { return }
        hoveredTabID = next
        onHoverTab?(next)
    }

    // MARK: Layout

    /// One line of the list: a kind group's label, or a tab (its index in `tabs`).
    private enum Item: Equatable {
        case group(String)
        case tab(Int)
    }

    private func items(upTo count: Int) -> [Item] {
        var out: [Item] = []
        var group: String?
        for index in 0..<min(count, tabs.count) {
            if style.groupsByKind {
                let name = Self.groupName(tabs[index].kind)
                if name != group { out.append(.group(name)) }
                group = name
            }
            out.append(.tab(index))
        }
        return out
    }

    /// One gap between every two tab rows (Lawrence msg 19245: "row spacing is uneven"); a row with a detail
    /// line is two lines tall, one without is one row tall (Leo 2026-11-06: "you got all these empty things").
    /// A group label is its own line.
    private func rowHeight(_ index: Int) -> CGFloat {
        style.rowHeight(hasDetail: index < rowViews.count && rowViews[index].hasDetail)
    }

    private func rowPitch(_ index: Int) -> CGFloat { rowHeight(index) + Metrics.space1 }
    private var groupHeight: CGFloat {
        let caption = Self.captionFont
        return ceil(caption.ascender - caption.descender) + Metrics.space3
    }
    /// The kind labels' font: the card's caption at the sidebar's density and text size.
    private static var captionFont: NSFont { Typography.system(.default, size: WorkspaceHoverCardView.tokens.captionSize, weight: .regular) }

    private func height(of items: [Item]) -> CGFloat {
        guard !items.isEmpty else { return 0 }
        let sum = items.reduce(CGFloat(0)) { total, item in
            if case let .tab(index) = item { return total + rowPitch(index) }
            return total + groupHeight
        }
        return sum - Metrics.space1
    }

    /// The scroll area's height: the whole list up to `rowLimit` and one more tabs, else `rowLimit` and a
    /// half rows, so the cut row says the list scrolls.
    private func listHeight(forTotal all: CGFloat) -> CGFloat {
        guard tabs.count > style.rowLimit + 1 else { return all }
        // `rowLimit` and one more rows, then half of the next: the cut row says the list scrolls.
        let shown = height(of: items(upTo: style.rowLimit + 1)) + rowPitch(style.rowLimit + 1) / 2
        return min(all, shown)
    }

    private var listHeight: CGFloat { listHeight(forTotal: height(of: items(upTo: tabs.count))) }

    override var intrinsicContentSize: NSSize {
        // As wide as the widest row's title and whole detail line (the card caps it at its max width).
        let outset2 = 2 * WorkspaceTabHoverCardRow.fillOutset
        var maxWidth: CGFloat = 0
        for index in 0..<min(tabs.count, rowViews.count) {
            maxWidth = max(maxWidth, rowViews[index].preferredWidth - outset2)
        }
        return NSSize(width: maxWidth, height: listHeight)
    }

    /// The row's ✕ closes its tab while the card has `onClose`; with none the row shows no ✕.
    private func wireClose(_ row: WorkspaceTabHoverCardRow) {
        guard onClose != nil else { row.onClose = nil; return }
        row.onClose = { [weak self, weak row] in
            guard let self, let row, let index = self.rowViews.firstIndex(where: { $0 === row }),
                  index < self.tabs.count else { return }
            self.onClose?(self.tabs[index].id)
        }
    }

    private func updateRows() {
        let count = tabs.count
        while rowViews.count < count {
            let row = WorkspaceTabHoverCardRow(style: style)
            row.onActivate = { [weak self, weak row] in
                guard let self, let row, let index = self.rowViews.firstIndex(where: { $0 === row }),
                      index < self.tabs.count else { return }
                self.selectedIndex = index
                self.updateSelection()
                self.onSelect?(self.tabs[index].id)
            }
            row.onHoverChange = { [weak self, weak row] hovering in
                guard let self, !self.isReconfiguringRows, let row,
                      let index = self.rowViews.firstIndex(where: { $0 === row }),
                      index < self.tabs.count else { return }
                if hovering { self.hoveredRowIndex = index }
                else if self.hoveredRowIndex == index { self.hoveredRowIndex = nil }
                self.syncHoverTab()
            }
            wireClose(row)
            document.addSubview(row)
            rowViews.append(row)
        }
        for index in rowViews.indices {
            let hidden = index >= count
            if rowViews[index].isHidden != hidden { rowViews[index].isHidden = hidden }
            if hidden { rowViews[index].isHovered = false }
            else { rowViews[index].configure(tabs[index], now: now, machine: machine) }
        }
        let groups = items(upTo: count).compactMap { item -> String? in
            if case let .group(name) = item { return name }
            return nil
        }
        while groupLabels.count < groups.count {
            let label = ChromeLabel(labelWithString: "")
            label.font = Self.captionFont
            document.addSubview(label)
            groupLabels.append(label)
        }
        for (index, label) in groupLabels.enumerated() {
            let hidden = index >= groups.count
            if label.isHidden != hidden { label.isHidden = hidden }
            if !hidden, label.stringValue != groups[index] { label.stringValue = groups[index] }
        }
        invalidateIntrinsicContentSize()
        needsLayout = true
        updateSelection()
        applyColors()
    }

    private func place(_ view: NSView, _ rect: NSRect) { if view.frame != rect { view.frame = rect } }

    override func layout() {
        super.layout()
        let outset = WorkspaceTabHoverCardRow.fillOutset
        let width = bounds.width + 2 * outset
        place(container, CGRect(x: -outset, y: 0, width: width, height: bounds.height))
        let shown = items(upTo: tabs.count)
        let totalHeight = height(of: shown)
        let list = listHeight(forTotal: totalHeight)
        place(scrollView, CGRect(x: 0, y: 0, width: width, height: list))
        // A list that fits has no scroller: a legacy one (a mouse, or "Show scroll bars: Always") kept its width at the
        // rows' right though nothing scrolled, so each row's fill stopped short of the card's right edge (Lawrence
        // 2026-11-09, "right spacing is bad for the hover card"). A list that scrolls gives the legacy scroller its
        // width; an overlay scroller takes none.
        let scrolls = totalHeight > list + 0.5
        if scrollView.hasVerticalScroller != scrolls { scrollView.hasVerticalScroller = scrolls }
        let contentWidth = NSScrollView.contentSize(forFrameSize: NSSize(width: width, height: list), horizontalScrollerClass: nil,
                                                    verticalScrollerClass: scrolls ? NSScroller.self : nil,
                                                    borderType: scrollView.borderType, controlSize: .regular,
                                                    scrollerStyle: scrollView.scrollerStyle).width
        place(document, CGRect(x: 0, y: 0, width: contentWidth, height: totalHeight))
        var y: CGFloat = 0, group = 0
        let textX = outset + WorkspaceHoverCardView.textInset
        for item in shown {
            switch item {
            case let .tab(index):
                place(rowViews[index], CGRect(x: 0, y: y, width: contentWidth, height: rowHeight(index)))
                rowViews[index].layoutSubtreeIfNeeded()
                y += rowPitch(index)
            case .group:
                let label = groupLabels[group]
                let size = label.naturalSize, pad = label.alignmentRectInsets.left
                place(label, CGRect(x: textX - pad, y: y + groupHeight - size.height - Metrics.space1,
                                    width: min(size.width, contentWidth - textX + pad), height: size.height))
                group += 1
                y += groupHeight
            }
        }
    }

    /// The rows' fill reaches past this view's edges: a point there is still the list's.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.insetBy(dx: -WorkspaceTabHoverCardRow.fillOutset, dy: 0).contains(point) else { return nil }
        let local = superview.map { convert(point, from: $0) } ?? point
        for view in subviews.reversed() where !view.isHidden {
            if let hit = view.hitTest(local) { return hit }
        }
        return frame.contains(point) ? self : nil
    }

    func applyColors() {
        performWithTheme {
            for label in groupLabels { label.textColor = Palette.textTertiary }
        }
        rowViews.forEach { $0.applyColors() }
    }

    func handleHoverCardKeyDown(_ event: NSEvent) -> Bool {
        guard !tabs.isEmpty, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return false }
        switch event.keyCode {
        case 125: moveSelection(by: 1)
        case 126: moveSelection(by: -1)
        case 36, 76:
            guard showsKeyboardSelection else { return false }
            onSelect?(tabs[selectedIndex].id)
        default: return false
        }
        return true
    }

    func acceptsHoverCardMouse(at screenPoint: CGPoint, in panel: NSWindow) -> Bool {
        let windowPoint = panel.convertPoint(fromScreen: screenPoint)
        let point = superview?.convert(windowPoint, from: nil) ?? windowPoint
        var hit = hitTest(point)
        while let view = hit {
            // The whole list (its gaps and scroller too) takes the pointer: a click or a wheel between two
            // rows never falls through and ends the card.
            if view is WorkspaceTabHoverCardRow || view === scrollView { return true }
            hit = view.superview
        }
        return false
    }

    private func moveSelection(by delta: Int) {
        hoveredRowIndex = nil
        showsKeyboardSelection = true
        selectedIndex = (selectedIndex + delta + tabs.count) % tabs.count
        updateSelection()
        syncHoverTab()
        rowViews[selectedIndex].scrollToVisible(rowViews[selectedIndex].bounds)
    }

    private func updateSelection() {
        for (index, row) in rowViews.enumerated() where index < tabs.count {
            row.isKeyboardSelected = showsKeyboardSelection && index == selectedIndex
        }
    }

    /// `tabs` by kind group (agents, terminals, pages, other), each group in the tabs' own order.
    private static func grouped(_ tabs: [SidebarTab]) -> [SidebarTab] {
        tabs.enumerated().sorted { lhs, rhs in
            let a = groupRank(lhs.element.kind), b = groupRank(rhs.element.kind)
            return a == b ? lhs.offset < rhs.offset : a < b
        }.map(\.element)
    }

    private static func groupRank(_ kind: SidebarTabKind) -> Int {
        switch kind {
        case .agentChat, .conversation: 0
        case .terminal, .remoteTerminal: 1
        case .browser: 2
        case .newTab, .other: 3
        }
    }

    private static func groupName(_ kind: SidebarTabKind) -> String {
        switch groupRank(kind) {
        case 0: Strings.hoverCardGroupAgents
        case 1: Strings.hoverCardGroupTerminals
        case 2: Strings.hoverCardGroupPages
        default: Strings.hoverCardGroupOther
        }
    }
}

/// The tab list's flipped containers (its outset frame and the scroll view's document).
private final class WorkspaceTabHoverDocument: NSView {
    override var isFlipped: Bool { true }
}
