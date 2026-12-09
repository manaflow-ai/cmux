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
    /// The menu's theme scope, passed to any hosted ``MenuIdentityHeaderView``.
    var scope: ThemeScope?
    /// Hosted identity header (name field + color swatches) when the menu carries one.
    private(set) var identityHeader: MenuIdentityHeaderView?
    /// Back-reference to the owning ``GlassMenu`` so active menus are discovered from window child panels.
    weak var owner: GlassMenu?
    /// Presentation style (`standard` vs Helium-style `browserMore` with full-bleed separators and wider rhythm).
    var chromeStyle: GlassMenu.ChromeStyle = .standard
    /// Whether this list draws a child submenu (keeps submenus snug instead of forcing the root's 303 pt width).
    var isSubmenu = false
    /// A one-line row's height: the look's, else the menu row token.
    private var rowHeight: CGFloat { look.rowHeight ?? GlassMenuMaterial.rowHeight }
    private var rows: [GlassMenuRow] = []
    private var views: [NSView] = []
    private var highlighted: Int?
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
        identityHeader = nil
        views.forEach { $0.removeFromSuperview() }
        let iconColumn = rows.contains { $0.item?.view == nil && $0.item?.image != nil }
        views = rows.enumerated().map { index, row in
            guard let item = row.item else {
                if chromeStyle == .browserMore {
                    return GlassMenuSeparatorView(inset: 0, inkShare: look.separator.inkShare, fullBleed: true,
                                                  height: Self.browserMoreSeparatorHeight, lineWidth: 1)
                }
                return GlassMenuSeparatorView(inset: look.resolvedPadding, inkShare: look.separator.inkShare)
            }
            if let header = item.view as? MenuIdentityHeaderView {
                let inset = horizontalInset
                header.glassMenuLayout = MenuIdentityHeaderView.GlassMenuLayout(
                    boxInset: inset,
                    boxRadius: resolvedHighlightRadius(inset: inset),
                    contentInset: MenuMetrics.separatorInset
                )
                if let scope { header.adoptMenuScope(scope) }
                header.onCloseMenu = { [weak self] in self?.onCancel() }
                header.onArrowOut = { [weak self] direction in self?.moveFromHeader(by: direction) }
                header.onFocusField = { [weak self] in self?.highlight(nil) }
                identityHeader = header
                return header
            }
            let view = makeRow(item, iconColumn: iconColumn)
            view.onActivate = { [weak self] in self?.onPick(index) }
            view.onHover = { [weak self] in self?.onHoverRow(index) }
            return view
        }
        views.forEach(addSubview)
        setAccessibilityRole(.menu)
    }

    /// Moves focus out of an identity header's name field onto the first or last interactive row.
    func moveFromHeader(by direction: Int) {
        window?.makeFirstResponder(self)
        highlight(step(from: nil, by: direction))
    }

    /// Corner radius concentric with the menu card's outer corner at `inset`.
    private func resolvedHighlightRadius(inset: CGFloat) -> CGFloat {
        let defaultPanelRadius = chromeStyle == .browserMore
            ? (GlassMenuMaterial.cornerRadius == 0 ? 0 : GlassMenu.browserMoreCornerRadius)
            : GlassMenuMaterial.menuCornerRadius
        let panelRadius = look.cornerRadius ?? defaultPanelRadius
        return look.highlightRadius ?? Metrics.cornerRadius(nestedIn: panelRadius, inset: inset)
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
        layout.fillRadius = chromeStyle == .browserMore && look.highlightRadius == nil
            ? 0
            : resolvedHighlightRadius(inset: inset)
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

    /// The size the rows ask for: the widest row within ``minWidth`` and ``maxWidth``, every row's
    /// height and the inset above and below.
    func fittingMenuSize() -> CGSize {
        let hInset = horizontalInset
        let vPad = verticalPadding
        let sepHeight = activeSeparatorHeight
        var width = effectiveMinWidth
        var height = vPad * 2
        for view in views {
            let size = view.fittingSize
            if let header = view as? MenuIdentityHeaderView {
                width = max(width, header.fittingSize.width)
                height += header.fittingSize.height
            } else if view is GlassMenuSeparatorView {
                height += sepHeight
            } else {
                width = max(width, size.width + hInset * 2)
                height += max(size.height, rowHeight)
            }
        }
        return CGSize(width: min(width, effectiveMaxWidth).rounded(.up), height: height.rounded(.up))
    }

    override func layout() {
        super.layout()
        let hInset = horizontalInset
        let sepHeight = activeSeparatorHeight
        var y = verticalPadding
        for view in views {
            if let header = view as? MenuIdentityHeaderView {
                let height = header.fittingSize.height
                header.frame = CGRect(x: 0, y: y, width: bounds.width, height: height)
                y += height
                continue
            }
            let isSeparator = view is GlassMenuSeparatorView
            let height = isSeparator ? sepHeight : max(view.fittingSize.height, rowHeight)
            let fullBleed = isSeparator && chromeStyle == .browserMore
            view.frame = CGRect(x: fullBleed ? 0 : hInset, y: y,
                                width: fullBleed ? bounds.width : bounds.width - hInset * 2, height: height)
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
        let moved = index != highlighted
        guard moved else { return }
        highlighted = index
        for (offset, view) in views.enumerated() {
            guard let row = view as? PopupRowView else { continue }
            row.isHighlighted = offset == index
            row.setAccessibilitySelected(offset == index)
        }
        if let index, let row = views[index] as? PopupRowView { postAccessibility(row, Self.menuItemSelected, nil) }
    }

    func highlightFirst() { highlight(step(from: nil, by: 1)) }

    /// The highlighted row (nil: none).
    var highlightedIndex: Int? { highlighted }

    /// Reads every stepper row's value and buttons again (its owner's state changed).
    func refreshControls() {
        views.compactMap { $0 as? GlassMenuStepperRowView }.forEach { $0.refresh() }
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
        let titles = rows.map { row in row.item.flatMap { $0.view == nil && $0.isEnabled && !Self.isSectionHeader($0) ? $0.title : nil } }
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
            if let item = rows[next].item, item.view == nil, item.isEnabled, !Self.isSectionHeader(item) { return next }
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
    /// (⌘, opens Settings), instead of going nowhere — except while editing an identity header's
    /// name field so standard text-editing shortcuts (⌘A/⌘C/⌘V/⌘X/⌘Z) reach the field editor.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let header = identityHeader, let responder = window?.firstResponder as? NSView, responder.isDescendant(of: header) {
            return super.performKeyEquivalent(with: event)
        }
        return onKeyEquivalent(event) || super.performKeyEquivalent(with: event)
    }

}
