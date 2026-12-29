import AppKit

/// The rows of a ``GlassMenu`` on the menu grid: ``MenuMetrics/highlightInset`` around them, the
/// icon at ``MenuMetrics/iconX``, the text on ``MenuMetrics/textX(iconColumn:stateColumn:)``, the
/// shortcut or chevron ``MenuMetrics/trailing`` from the edge, rows ``GlassMenuMaterial/rowHeight``
/// high, separators a hairline ``MenuMetrics/separatorInset`` in from the edges.
@MainActor
final class GlassMenuListView: NSView {
    var onPick: (Int) -> Void = { _ in }
    var onCloseAndRun: (NSMenuItem) -> Void = { _ in }
    var onOpenSubmenu: (Int) -> Void = { _ in }
    var onHoverRow: (Int) -> Void = { _ in }
    var onBack: () -> Void = {}
    /// A key equivalent of one of the menu's items was pressed while the menu had the keys.
    var onKeyEquivalent: (NSEvent) -> Bool = { _ in false }
    /// Typing picked row `index` (``GlassMenuTypeSelect``); the list highlights it unless the owner says otherwise.
    lazy var onTypeSelect: (Int) -> Void = { [weak self] index in self?.highlight(index) }
    /// Escape reached the list (the popup host's own Escape closes the menu first when it sees it).
    var onCancel: () -> Void = {}
    /// Tells VoiceOver of a change (tests record it instead).
    var postAccessibility: (Any, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]?) -> Void = {
        NSAccessibility.post(element: $0, notification: $1, userInfo: $2)
    }
    /// VoiceOver's notification that a menu's highlighted item changed, as an `NSMenu` posts it.
    static let menuItemSelected = NSAccessibility.Notification(rawValue: "AXMenuItemSelected")
    /// VoiceOver's notifications that a menu opened and closed, as an `NSMenu` posts them.
    static let menuOpened = NSAccessibility.Notification(rawValue: "AXMenuOpened")
    static let menuClosed = NSAccessibility.Notification(rawValue: "AXMenuClosed")

    private var typeSelect = GlassMenuTypeSelect()

    /// The theme file's menu look (``MenuLook``), set before each ``load(_:)``; standard is today's grid.
    var look = MenuLook.standard
    /// Presentation style (`standard` vs Helium-style `browserMore` with full-bleed separators and wider rhythm).
    var chromeStyle: GlassMenu.ChromeStyle = .standard
    /// Whether this list draws a child submenu (keeps submenus snug instead of forcing the root's 303 pt width).
    var isSubmenu = false
    /// A one-line row's height: the look's, else the menu row token.
    private var rowHeight: CGFloat { look.rowHeight ?? GlassMenuMaterial.rowHeight }
    struct RowHeightsKey: Equatable {
        let loadGeneration: Int
        let rowHeight: CGFloat
        let separatorHeight: CGFloat
        let scale: CGFloat
    }

    struct LayoutKey: Equatable {
        let width: CGFloat
        let height: CGFloat
        let hInset: CGFloat
        let vPad: CGFloat
        let sepHeight: CGFloat
        let rowHeight: CGFloat
        let isBrowserMore: Bool
        let loadGeneration: Int
        let scale: CGFloat
    }

    private var rows: [GlassMenuRow] = []
    private var views: [NSView] = []
    private var highlighted: Int?
    private var loadGeneration = 0
    private(set) var cachedRowHeights: (key: RowHeightsKey, heights: [CGFloat])?
    private(set) var cachedLayoutKey: LayoutKey?
    /// The rows' least and most width (points): a menu is as wide as its longest row within them.
    static let minWidth: CGFloat = 220
    /// Top-level Helium-style browser More menu width (matches Helium's 303 pt card).
    static let browserMoreMinWidth: CGFloat = 303
    /// Compact submenu floor for `.browserMore` (lets narrow submenus like Find and Edit hug ~144 pt).
    static let browserMoreSubmenuMinWidth: CGFloat = 140
    static let maxWidth: CGFloat = 360
    /// Generous submenu ceiling for `.browserMore` (live Bookmarks and History titles).
    static let browserMoreSubmenuMaxWidth: CGFloat = 460
    static let separatorHeight: CGFloat = MenuMetrics.separatorHeight
    /// Full-bleed separator band in `.browserMore` (8 pt above + 1 pt hairline + 8 pt below).
    static let browserMoreSeparatorHeight: CGFloat = 17

    private var effectiveMinWidth: CGFloat {
        guard chromeStyle == .browserMore else { return Self.minWidth }
        return isSubmenu ? Self.browserMoreSubmenuMinWidth : Self.browserMoreMinWidth
    }

    private var effectiveMaxWidth: CGFloat {
        chromeStyle == .browserMore && isSubmenu ? Self.browserMoreSubmenuMaxWidth : Self.maxWidth
    }

    var verticalPadding: CGFloat {
        if let padding = look.padding { return padding }
        return chromeStyle == .browserMore ? 8 : MenuMetrics.highlightInset
    }

    private var horizontalInset: CGFloat {
        if let padding = look.padding { return padding }
        return chromeStyle == .browserMore ? 0 : MenuMetrics.highlightInset
    }

    private var activeSeparatorHeight: CGFloat {
        chromeStyle == .browserMore ? Self.browserMoreSeparatorHeight : Self.separatorHeight
    }

    private var iconBoxSize: CGFloat {
        chromeStyle == .browserMore ? 16 : MenuMetrics.iconSize
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    func load(_ rows: [GlassMenuRow]) {
        self.rows = rows
        highlighted = nil
        loadGeneration += 1
        cachedRowHeights = nil
        cachedLayoutKey = nil
        views.forEach { $0.removeFromSuperview() }
        let iconColumn = rows.contains { $0.item?.image != nil }
        views = rows.enumerated().map { index, row in
            guard let item = row.item else {
                if chromeStyle == .browserMore {
                    return GlassMenuSeparatorView(inset: 0, inkShare: look.separator.inkShare, fullBleed: true,
                                                  height: Self.browserMoreSeparatorHeight, lineWidth: 1)
                }
                return GlassMenuSeparatorView(inset: look.resolvedPadding, inkShare: look.separator.inkShare)
            }
            let view = makeRow(item, iconColumn: iconColumn)
            view.onActivate = { [weak self] in self?.onPick(index) }
            view.onHover = { [weak self] in self?.onHoverRow(index) }
            return view
        }
        views.forEach(addSubview)
        setAccessibilityRole(.menu)
    }

    private func makeRow(_ item: NSMenuItem, iconColumn: Bool) -> PopupRowView {
        var layout = PopupRowView.Layout()
        let inset = horizontalInset
        if chromeStyle == .browserMore {
            layout.leading = max(0, 20 - inset)
            layout.leadingColumn = iconColumn ? iconBoxSize : 0
            layout.gap = iconColumn ? 12 : 0
            layout.trailing = max(0, (item is GlassMenuStepperItem ? 16 : 20) - inset)
            layout.trailingGap = 24
        } else {
            layout.leading = max(0, MenuMetrics.iconX - inset)
            layout.leadingColumn = iconColumn ? MenuMetrics.iconSize : 0
            layout.gap = iconColumn ? MenuMetrics.iconGap : 0
            layout.trailing = max(0, MenuMetrics.trailing - inset)
            layout.trailingGap = MenuMetrics.shortcutGap
        }
        layout.minHeight = rowHeight
        layout.hoverFills = false
        // The pill is concentric with the panel (outer radius minus padding) unless `.browserMore`
        // (full-bleed edge-to-edge highlight matching Helium) or a theme file's menu look sets it.
        let defaultPanelRadius = chromeStyle == .browserMore
            ? (GlassMenuMaterial.cornerRadius == 0 ? 0 : GlassMenu.browserMoreCornerRadius)
            : GlassMenuMaterial.menuCornerRadius
        let panelRadius = look.cornerRadius ?? defaultPanelRadius
        let defaultFillRadius: CGFloat = chromeStyle == .browserMore
            ? 0
            : Metrics.cornerRadius(nestedIn: panelRadius, inset: inset)
        layout.fillRadius = look.highlightRadius ?? defaultFillRadius
        if let stepper = item as? GlassMenuStepperItem {
            let row = GlassMenuStepperRowView(stepper, leading: iconColumn ? icon(item.image) : nil, layout: layout)
            row.onNewValue = { [weak self, weak row] value in
                guard let self, let row else { return }
                postAccessibility(row, .announcementRequested,
                                  [.announcement: value, .priority: NSAccessibilityPriorityLevel.high.rawValue])
            }
            row.onCloseAndRun = { [weak self] actionItem in self?.onCloseAndRun(actionItem) }
            if let identifier = item.identifier { row.setAccessibilityIdentifier(identifier.rawValue) }
            return row
        }
        if Self.isSectionHeader(item) {
            layout.leadingColumn = 0
            layout.gap = 0
            let row = PopupRowView(leading: nil, title: item.title, subtitle: nil, trailing: nil, layout: layout, interactive: false)
            row.titleLabel.font = Typography.system(size: Typography.body.pointSize, weight: TypeScale.emphasis)
            row.titleLabel.ink = chromeStyle == .browserMore ? .primary : .secondary
            if let identifier = item.identifier { row.setAccessibilityIdentifier(identifier.rawValue) }
            return row
        }
        var subtitle: String?
        if #available(macOS 14.4, *) { subtitle = item.subtitle }
        let isHeader = !item.isEnabled && item.action == nil && item.submenu == nil
            && (subtitle != nil || item.image != nil || item.identifier?.rawValue.hasSuffix(".header") == true)
        let destructive = look.destructiveInk == .standard && item.isEnabled && Self.isDestructive(item)
        let row = PopupRowView(leading: iconColumn ? icon(item.image, destructive: destructive) : nil, title: item.title, subtitle: subtitle,
                               trailing: trailing(item), layout: layout, interactive: !isHeader)
        if !isHeader { row.isEnabled = item.isEnabled }
        if destructive { row.titleLabel.ink = .danger }
        if look.subtitle == .muted { row.subtitleLabel.ink = .tertiary }
        if let identifier = item.identifier { row.setAccessibilityIdentifier(identifier.rawValue) }
        if !isHeader { row.setAccessibilityRole(.menuItem) }
        return row
    }

    private static func isDestructive(_ item: NSMenuItem) -> Bool {
        guard let attributed = item.attributedTitle, attributed.length > 0,
              let color = attributed.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        else { return false }
        return color == .systemRed
    }

    private func icon(_ image: NSImage?, destructive: Bool = false) -> NSView {
        let view = ThemedImageView()
        let isTemplate = image?.isTemplate ?? true
        view.image = isTemplate ? image?.fittedToMenuIconBox() : image
        view.imageScaling = .scaleProportionallyDown
        // A symbol in the secondary ink, as the Codex menu's light icons: the text leads the row. The glass's veil
        // holds that ink at 3:1 or more in every theme (``GlassMenuMaterial/veil(for:)``). An avatar keeps its colors.
        if isTemplate { view.ink = destructive ? .danger : .secondary }
        let iconSize = iconBoxSize
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: iconSize),
            view.heightAnchor.constraint(equalToConstant: iconSize),
        ])
        return view
    }

    private func trailing(_ item: NSMenuItem) -> NSView? {
        if item.submenu != nil { return symbol("chevron.right", ink: .tertiary) }
        if item.state == .on { return symbol("checkmark", ink: .primary) }
        if item.state == .mixed { return symbol("minus", ink: .primary) }
        guard let text = GlassMenuRow.shortcut(item) else { return nil }
        let label = PopupRowView.shortcut(text)
        if chromeStyle == .browserMore, look.shortcuts != .muted, let themed = label as? ThemedLabel { themed.ink = .secondary }
        return label
    }

    private func symbol(_ name: String, ink: ThemeInk) -> NSView {
        let view = ThemedImageView()
        view.image = NSImage.menuSymbol(name)
        view.ink = ink
        return view
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        cachedRowHeights = nil
        cachedLayoutKey = nil
        needsLayout = true
    }

    private func resolvedRowHeights(rowHeight: CGFloat, sepHeight: CGFloat, scale: CGFloat) -> [CGFloat] {
        let key = RowHeightsKey(loadGeneration: loadGeneration, rowHeight: rowHeight, separatorHeight: sepHeight, scale: scale)
        if let cached = cachedRowHeights, cached.key == key, cached.heights.count == views.count {
            return cached.heights
        }
        var heights: [CGFloat] = []
        heights.reserveCapacity(views.count)
        for view in views {
            if view is GlassMenuSeparatorView {
                heights.append(sepHeight)
            } else {
                heights.append(max(view.fittingSize.height, rowHeight))
            }
        }
        cachedRowHeights = (key, heights)
        return heights
    }

    /// The size the rows ask for: the widest row within ``minWidth`` and ``maxWidth``, every row's
    /// height and the inset above and below.
    func fittingMenuSize() -> CGSize {
        let hInset = horizontalInset
        let vPad = verticalPadding
        let sepHeight = activeSeparatorHeight
        let minRowHeight = rowHeight
        let scale = window?.backingScaleFactor ?? 2
        var width = effectiveMinWidth
        var height = vPad * 2
        var heights: [CGFloat] = []
        heights.reserveCapacity(views.count)
        for view in views {
            if view is GlassMenuSeparatorView {
                heights.append(sepHeight)
                height += sepHeight
            } else {
                let size = view.fittingSize
                width = max(width, size.width + hInset * 2)
                let h = max(size.height, minRowHeight)
                heights.append(h)
                height += h
            }
        }
        let key = RowHeightsKey(loadGeneration: loadGeneration, rowHeight: minRowHeight, separatorHeight: sepHeight, scale: scale)
        cachedRowHeights = (key, heights)
        return CGSize(width: min(width, effectiveMaxWidth).rounded(.up), height: height.rounded(.up))
    }

    override func layout() {
        super.layout()
        let hInset = horizontalInset
        let vPad = verticalPadding
        let sepHeight = activeSeparatorHeight
        let minRowHeight = rowHeight
        let isBrowserMore = chromeStyle == .browserMore
        let scale = window?.backingScaleFactor ?? 2
        let key = LayoutKey(
            width: bounds.width,
            height: bounds.height,
            hInset: hInset,
            vPad: vPad,
            sepHeight: sepHeight,
            rowHeight: minRowHeight,
            isBrowserMore: isBrowserMore,
            loadGeneration: loadGeneration,
            scale: scale
        )
        guard cachedLayoutKey != key else { return }
        cachedLayoutKey = key
        let heights = resolvedRowHeights(rowHeight: minRowHeight, sepHeight: sepHeight, scale: scale)
        var y = vPad
        for (index, view) in views.enumerated() {
            let isSeparator = view is GlassMenuSeparatorView
            let height = heights[index]
            let fullBleed = isSeparator && isBrowserMore
            let nextFrame = CGRect(x: fullBleed ? 0 : hInset, y: y,
                                   width: fullBleed ? bounds.width : bounds.width - hInset * 2, height: height)
            if view.frame != nextFrame { view.frame = nextFrame }
            y += height
        }
    }

    /// How many rows (separators included) the list shows.
    var rowCount: Int { rows.count }
    func row(at index: Int) -> GlassMenuRow? { rows.indices.contains(index) ? rows[index] : nil }
    /// The row whose view holds `point` (the list's coordinates), or nil on the inset.
    func index(at point: CGPoint) -> Int? { views.firstIndex { $0.frame.contains(point) } }
    func view(at index: Int) -> NSView? { views.indices.contains(index) ? views[index] : nil }

    /// Highlights row `index` (nil: none). VoiceOver follows it as it follows an `NSMenu`'s highlight:
    /// the row is the menu's selected item and a new one is announced.
    func highlight(_ index: Int?) {
        let previous = highlighted
        guard index != previous else { return }
        highlighted = index
        if let previous, views.indices.contains(previous), let row = views[previous] as? PopupRowView {
            row.isHighlighted = false
            row.setAccessibilitySelected(false)
        }
        if let index, views.indices.contains(index), let row = views[index] as? PopupRowView {
            row.isHighlighted = true
            row.setAccessibilitySelected(true)
            postAccessibility(row, Self.menuItemSelected, nil)
        }
    }

    func highlightFirst() { highlight(step(from: nil, by: 1)) }

    /// The highlighted row (nil: none).
    var highlightedIndex: Int? { highlighted }

    /// Reads every stepper row's value and buttons again (its owner's state changed).
    func refreshControls() {
        var refreshed = false
        for case let stepper as GlassMenuStepperRowView in views {
            stepper.refresh()
            refreshed = true
        }
        if refreshed {
            cachedRowHeights = nil
            cachedLayoutKey = nil
        }
    }

    /// The stepper row at `index`, if that row is one.
    func stepperRow(at index: Int) -> GlassMenuStepperRowView? { view(at: index) as? GlassMenuStepperRowView }

    /// True for `NSMenuItem.sectionHeader(title:)` (macOS 14+): non-interactive even when `autoenablesItems == false`.
    static func isSectionHeader(_ item: NSMenuItem) -> Bool {
        if #available(macOS 14.0, *) { return item.isSectionHeader }
        return false
    }

    /// Typing jumps to the row whose title starts with the letters (``GlassMenuTypeSelect``); false
    /// when `event` types no letter or no row matches.
    func typeSelect(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let characters = event.characters, characters.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) })
        else { return false }
        let titles = rows.map { row in row.item.flatMap { $0.isEnabled && !Self.isSectionHeader($0) ? $0.title : nil } }
        guard let index = typeSelect.pick(characters, at: event.timestamp, titles: titles, current: highlighted) else { return false }
        onTypeSelect(index)
        return true
    }

    /// The next enabled row from `index` in `direction`, wrapping.
    private func step(from index: Int?, by direction: Int) -> Int? {
        guard !rows.isEmpty else { return nil }
        var next = index ?? (direction > 0 ? -1 : rows.count)
        for _ in rows.indices {
            next = (next + direction + rows.count) % rows.count
            if let item = rows[next].item, item.isEnabled, !Self.isSectionHeader(item) { return next }
        }
        return nil
    }

    override func keyDown(with event: NSEvent) {
        // A stepper row takes Left, Right and Return itself (− and +, reset): the menu stays open.
        if let highlighted, let stepper = stepperRow(at: highlighted), stepper.handleKey(event) { return }
        switch event.keyCode {
        case 125: highlight(step(from: highlighted, by: 1))  // Down
        case 126: highlight(step(from: highlighted, by: -1))  // Up
        case 124: if let highlighted { onOpenSubmenu(highlighted) }  // Right
        case 123: onBack()  // Left (Escape is the popup host's: it closes the whole menu)
        case 36, 76, 49: if let highlighted { onPick(highlighted) }  // Return, Enter, Space
        case 53: onCancel()  // Escape
        default: if !onKeyEquivalent(event), !typeSelect(event) { super.keyDown(with: event) }
        }
    }

    override func cancelOperation(_ sender: Any?) { onCancel() }

    /// A shortcut pressed while the menu is open runs its row, as it does in an open `NSMenu`
    /// (⌘, opens Settings), instead of going nowhere.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        onKeyEquivalent(event) || super.performKeyEquivalent(with: event)
    }

}
