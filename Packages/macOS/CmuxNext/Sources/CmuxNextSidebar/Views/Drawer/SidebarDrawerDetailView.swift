import AppKit
import CmuxNextDesign
import CmuxNextIcons
import QuartzCore

/// Detail column of the expanded sidebar drawer: mode title header, search box, filter strip,
/// grouped scrollable item list, and empty state.
final class SidebarDrawerDetailView: NSView, NSTextFieldDelegate {
    var onAction: ((SidebarDrawerAction) -> Void)?
    var onClose: (() -> Void)?

    var titlebarHeight: CGFloat = Metrics.titlebarHeight {
        didSet { if oldValue != titlebarHeight { needsLayout = true } }
    }

    private(set) var mode: SidebarDrawerMode = .threads
    private(set) var activeFilter: SidebarDrawerFilter = .all
    private var content = SidebarDrawerContent()
    private var searchQuery = ""

    private let headerTitle = ChromeLabel(labelWithString: "")
    private let countLabel = ChromeLabel(labelWithString: "")
    private let markAllButton = SidebarIconButton(symbol: "checkmark.circle", label: Strings.priorityMarkAllRead)
    private let searchBox = NSView()
    private let searchIcon = DecorativeImageView()
    private let searchField = NSTextField()
    private let clearSearchButton = SidebarIconButton(symbol: "xmark.circle.fill", label: Strings.drawerClearSearch)
    private let filterRow = NSView()
    private var filterChips: [SidebarDrawerFilterChip] = []
    private let scrollView = SidebarScrollView()
    private let documentView = DrawerFlippedDocument()
    private lazy var edgeFade = ScrollEdgeFadeView(scrollView: scrollView)
    private let emptyContainer = NSView()
    private let emptyIcon = DecorativeImageView()
    private let emptyLabel = ChromeLabel(labelWithString: "")
    private let hintLabel = ChromeLabel(labelWithString: Strings.drawerSwipeHint)

    private var sectionHeaders: [ChromeLabel] = []
    private var rowViews: [SidebarDrawerRowView] = []
    private var groupedSections: [(title: String, items: [SidebarDrawerItem])] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        buildHierarchy()
        reloadList()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func buildHierarchy() {
        headerTitle.lineBreakMode = .byTruncatingTail
        markAllButton.onPress = { [weak self] in
            guard let self else { return }
            self.onAction?(.markAllRead(self.mode))
        }
        [headerTitle, countLabel, markAllButton].forEach(addSubview)

        searchBox.wantsLayer = true
        searchIcon.image = NSImage.icon(symbol: "magnifyingglass", size: 13)
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.delegate = self
        searchField.lineBreakMode = .byTruncatingTail
        clearSearchButton.isHidden = true
        clearSearchButton.onPress = { [weak self] in self?.clearSearch() }
        [searchIcon, searchField, clearSearchButton].forEach(searchBox.addSubview)
        addSubview(searchBox)

        addSubview(filterRow)

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        SystemScrollers.followThin(scrollView, scrollOnly: true)
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentView.drawsBackground = false
        scrollView.documentView = documentView
        addSubview(edgeFade)

        emptyLabel.alignment = .center
        hintLabel.alignment = .center
        [emptyIcon, emptyLabel, hintLabel].forEach(emptyContainer.addSubview)
        addSubview(emptyContainer)
    }

    func show(mode: SidebarDrawerMode, content: SidebarDrawerContent) {
        let modeChanged = self.mode != mode
        let itemsChanged = self.content.items(for: mode) != content.items(for: mode)
        self.mode = mode
        self.content = content
        guard modeChanged || itemsChanged else { return }
        if modeChanged {
            activeFilter = .all
            searchQuery = ""
            searchField.stringValue = ""
            clearSearchButton.isHidden = true
            rebuildFilterChips()
        }
        reloadList()
    }

    /// Clears active search query; returns true when search had text (for Escape handling).
    @discardableResult
    func clearSearchIfNeeded() -> Bool {
        guard !searchQuery.isEmpty else { return false }
        clearSearch()
        return true
    }

    func focusSearch() {
        _ = FocusRoute(.person, "focusing the sidebar drawer search field").moveKeyboard(in: window, to: searchField)
    }

    private func clearSearch() {
        searchQuery = ""
        searchField.stringValue = ""
        clearSearchButton.isHidden = true
        reloadList()
    }

    func controlTextDidChange(_ obj: Notification) {
        searchQuery = searchField.stringValue
        clearSearchButton.isHidden = searchQuery.isEmpty
        reloadList()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            if !clearSearchIfNeeded() { onClose?() }
            return true
        }
        return false
    }

    override func cancelOperation(_ sender: Any?) {
        if !clearSearchIfNeeded() { onClose?() }
    }

    private func rebuildFilterChips() {
        for chip in filterChips { chip.removeFromSuperview() }
        filterChips = mode.filters.map { filter in
            let chip = SidebarDrawerFilterChip(filter: filter)
            chip.onPress = { [weak self] picked in
                self?.activeFilter = picked
                self?.reloadList()
            }
            filterRow.addSubview(chip)
            return chip
        }
    }

    private func reloadList() {
        if filterChips.isEmpty { rebuildFilterChips() }
        let allItems = content.items(for: mode)
        headerTitle.stringValue = mode.title
        searchField.placeholderString = mode.searchPlaceholder
        let markableCount = allItems.count(where: \.canMarkRead)
        markAllButton.isHidden = !mode.supportsMarkAllRead || markableCount == 0

        for chip in filterChips {
            let count = allItems.count { chip.filter.matches($0) }
            chip.configure(count: count, selected: chip.filter == activeFilter)
        }
        filterRow.isHidden = mode.filters.count <= 1

        let filtered = allItems.filter { activeFilter.matches($0) && $0.matchesQuery(searchQuery) }
        countLabel.stringValue = filtered.isEmpty ? "" : String(filtered.count)
        groupedSections = Self.group(filtered)

        for header in sectionHeaders { header.removeFromSuperview() }
        sectionHeaders.removeAll(keepingCapacity: true)
        // Rows are kept by item ID: a working agent's step or preview changes the content often, and a row made
        // again between mouse down and mouse up lost the click (an Allow or Deny press did nothing).
        var reusable = Dictionary(rowViews.map { ($0.item.id, $0) }, uniquingKeysWith: { first, _ in first })
        rowViews.removeAll(keepingCapacity: true)

        let now = Date()
        for section in groupedSections {
            let header = ChromeLabel(labelWithString: section.title)
            documentView.addSubview(header)
            sectionHeaders.append(header)
            for item in section.items {
                let row: SidebarDrawerRowView
                if let kept = reusable.removeValue(forKey: item.id) {
                    row = kept
                    if kept.item != item { kept.configure(item, now: now) }
                } else {
                    row = SidebarDrawerRowView(item: item, now: now)
                    row.onAction = { [weak self] action in self?.onAction?(action) }
                    documentView.addSubview(row)
                }
                rowViews.append(row)
            }
        }
        for row in reusable.values { row.removeFromSuperview() }

        let isEmpty = filtered.isEmpty
        emptyContainer.isHidden = !isEmpty
        edgeFade.isHidden = isEmpty
        if isEmpty {
            emptyIcon.image = NSImage.icon(symbol: mode.symbol, size: 24)
            emptyLabel.stringValue = searchQuery.isEmpty && activeFilter == .all ? mode.emptyMessage : Strings.drawerEmptySearch
        }
        needsLayout = true
        needsDisplay = true
    }

    private static func group(_ items: [SidebarDrawerItem]) -> [(title: String, items: [SidebarDrawerItem])] {
        var order: [String] = []
        var buckets: [String: [SidebarDrawerItem]] = [:]
        for item in items {
            if buckets[item.sectionKey] == nil { order.append(item.sectionKey) }
            buckets[item.sectionKey, default: []].append(item)
        }
        return order.compactMap { key in
            guard let list = buckets[key], !list.isEmpty else { return nil }
            return (sectionTitle(for: key), list)
        }
    }

    private static func sectionTitle(for key: String) -> String {
        switch key {
        case "needsYou": Strings.drawerSectionNeedsAttention
        case "terminals": Strings.drawerSectionTerminals
        case "working": Strings.drawerSectionWorking
        case "unread": Strings.drawerSectionUnread
        case "workspaces": Strings.drawerSectionWorkspaces
        case "archived": Strings.drawerSectionArchived
        default: Strings.drawerSectionRecent
        }
    }

    override func updateLayer() {
        performWithTheme {
            headerTitle.textColor = Palette.textPrimary
            countLabel.textColor = Palette.textTertiary
            searchBox.layer?.backgroundColor = Palette.chromeBackground.cgColor
            searchBox.layer?.cornerRadius = SidebarStyle.rowCornerRadius
            searchBox.layer?.cornerCurve = .continuous
            searchBox.layer?.borderWidth = Metrics.lineWidth(Metrics.dividerThickness)
            searchBox.layer?.borderColor = Palette.groupStroke.cgColor
            searchIcon.contentTintColor = Palette.textTertiary
            searchField.textColor = Palette.textPrimary
            emptyIcon.contentTintColor = Palette.textTertiary
            emptyLabel.textColor = Palette.textSecondary
            hintLabel.textColor = Palette.textTertiary
            for header in sectionHeaders { header.textColor = Palette.textTertiary }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let b = bounds
        let pad = Metrics.space3
        let innerW = max(0, b.width - pad * 2)

        headerTitle.font = NSFont.systemFont(ofSize: TypeScale.title, weight: TypeScale.emphasis)
        countLabel.font = NSFont.monospacedDigitSystemFont(ofSize: TypeScale.detail, weight: TypeScale.regular)
        searchField.font = SidebarStyle.titleFont
        emptyLabel.font = SidebarStyle.titleFont
        hintLabel.font = SidebarStyle.subtitleFont

        var y = titlebarHeight + Metrics.space2
        let headerH: CGFloat = 24
        let titleW = ceil(headerTitle.naturalSize.width)
        headerTitle.frame = NSRect(x: pad, y: y, width: max(0, min(titleW, innerW - 48)), height: headerH)
        let countW = ceil(countLabel.naturalSize.width)
        countLabel.frame = NSRect(x: headerTitle.frame.maxX + Metrics.space2, y: y + 4, width: countW, height: 16)
        if !markAllButton.isHidden {
            let side: CGFloat = 24
            markAllButton.frame = NSRect(x: b.width - pad - side, y: y, width: side, height: side)
        }
        y += headerH + Metrics.space2

        let searchH: CGFloat = 30
        searchBox.frame = NSRect(x: pad, y: y, width: innerW, height: searchH)
        searchIcon.frame = NSRect(x: 9, y: (searchH - 14) / 2, width: 14, height: 14)
        let clearSide: CGFloat = 20
        clearSearchButton.frame = NSRect(x: innerW - clearSide - 5, y: (searchH - clearSide) / 2, width: clearSide, height: clearSide)
        let fieldEnd = clearSearchButton.isHidden ? innerW - 8 : clearSearchButton.frame.minX - 4
        let fieldH = ceil(SidebarStyle.titleFont.boundingRectForFont.height) + 2
        searchField.frame = NSRect(x: 28, y: ((searchH - fieldH) / 2).rounded(), width: max(0, fieldEnd - 28), height: fieldH)
        y += searchH + Metrics.space2

        if !filterRow.isHidden {
            let chipH: CGFloat = 22
            filterRow.frame = NSRect(x: pad, y: y, width: innerW, height: chipH)
            let natural = filterChips.map(\.naturalWidth)
            let gaps = Metrics.space1 * CGFloat(max(0, filterChips.count - 1))
            let room = max(0, innerW - gaps)
            let fits = natural.reduce(0, +) <= room
            var chipX: CGFloat = 0
            for (chip, width) in zip(filterChips, natural) {
                let chipW = fits ? width : (filterChips.isEmpty ? 0 : room / CGFloat(filterChips.count))
                chip.frame = NSRect(x: chipX, y: 0, width: chipW, height: chipH)
                chipX += chipW + Metrics.space1
            }
            y += chipH + Metrics.space2
        }

        let listFrame = NSRect(x: 0, y: y, width: b.width, height: max(0, b.height - y))
        edgeFade.frame = listFrame
        emptyContainer.frame = listFrame
        edgeFade.layoutSubtreeIfNeeded()
        layoutDocument(width: listFrame.width)
        layoutEmpty(in: listFrame.size)
        scrollView.tile()
    }

    private func layoutDocument(width: CGFloat) {
        let pad = Metrics.space2
        let rowW = max(0, width - pad * 2)
        var y = Metrics.space1
        var rowIndex = 0
        for (sectionIdx, section) in groupedSections.enumerated() {
            if sectionIdx < sectionHeaders.count {
                let header = sectionHeaders[sectionIdx]
                header.font = SidebarStyle.headerFont
                let h = ceil(SidebarStyle.headerFont.boundingRectForFont.height) + Metrics.space2
                header.frame = NSRect(x: Metrics.space3, y: y + Metrics.space1, width: max(0, width - Metrics.space3 * 2), height: h)
                y += h + Metrics.space1
            }
            for item in section.items where rowIndex < rowViews.count {
                let row = rowViews[rowIndex]
                let h = SidebarDrawerRowView.height(for: item)
                row.frame = NSRect(x: pad, y: y, width: rowW, height: h)
                y += h + 2
                rowIndex += 1
            }
            y += Metrics.space2
        }
        documentView.frame = NSRect(x: 0, y: 0, width: width, height: max(y, scrollView.contentView.bounds.height))
    }

    private func layoutEmpty(in size: NSSize) {
        let centerY = min(size.height * 0.38, max(80, size.height / 2 - 20))
        emptyIcon.frame = NSRect(x: ((size.width - 26) / 2).rounded(), y: centerY - 26, width: 26, height: 26)
        emptyLabel.frame = NSRect(x: Metrics.space4, y: centerY + 8, width: max(0, size.width - Metrics.space4 * 2), height: 20)
        hintLabel.frame = NSRect(x: Metrics.space4, y: centerY + 30, width: max(0, size.width - Metrics.space4 * 2), height: 18)
    }
}

private final class DrawerFlippedDocument: NSView {
    nonisolated override var isFlipped: Bool { true }
}
