import AppKit

/// The top of a drawn menu that names its subject (the sidebar's workspace and group menus): the name and
/// color parts of a ``MenuIdentityHeaderView`` (the menu's first item, made for `NSMenu`), laid out as the
/// ``MenuHeaderField`` in effect says, with the search that variant offers. ``GlassMenu`` hosts it over its
/// rows and filters the rows on ``onQuery``.
@MainActor
final class GlassMenuHeaderView: NSView {
    let variant: MenuHeaderField
    /// The name box (nil: the menu renames nothing, a multi-row selection).
    let nameField: MenuNameField?
    let strip: MenuSwatchStrip?
    /// The second box of ``MenuHeaderField/searchBelow`` and ``MenuHeaderField/searchFirst``.
    private(set) var searchField: MenuNameField?
    private let titleLabel = NSTextField(labelWithString: "")
    private let pencil = NSButton()
    private let searchButton = NSButton()
    private let queryLabel = NSTextField(labelWithString: "")
    /// ``MenuHeaderField/searchFirst`` and ``MenuHeaderField/typeToFilter``: the pencil turned the title into the name box.
    private var editingName = false
    /// ``MenuHeaderField/toggle``: the name box is searching.
    private var toggledToSearch = false
    /// What the rows are filtered by ("" shows them all).
    private(set) var query = ""
    /// A gallery card: never takes the keys, renames or resets as it comes and goes.
    var isStatic = false

    /// The query changed: the menu filters its rows (`renames` offers the Rename row).
    var onQuery: (_ query: String, _ renames: Bool) -> Void = { _, _ in }
    /// Return in a box that searches: the menu runs its lit row (true when it ran one).
    var onSubmit: () -> Bool = { false }
    /// Up or Down in a box: the menu's rows take the keys and the press.
    var onArrow: (NSEvent) -> Void = { _ in }
    /// Closes the whole menu (Return in the name box, a swatch).
    var onClose: () -> Void = {} {
        didSet {
            nameField?.onCloseMenu = onClose
            strip?.onCloseMenu = onClose
        }
    }
    /// The header's height changed (a box came or went): the menu lays out its card again.
    var onResize: () -> Void = {}

    static let top: CGFloat = 10, boxHeight: CGFloat = 26, gap: CGFloat = 8, bottom: CGFloat = 6
    static var inset: CGFloat { MenuIdentityHeaderView.inset }
    static let boxRadius: CGFloat = 7

    /// Takes `source`'s name box and colors (the menu's own header item, never shown by AppKit here).
    init(source: MenuIdentityHeaderView, variant: MenuHeaderField) {
        self.variant = variant
        nameField = source.field
        strip = source.strip
        super.init(frame: .zero)
        nameField?.removeFromSuperview()
        strip?.removeFromSuperview()
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") } // crash-allow: never decoded from a nib

    override var isFlipped: Bool { true }

    /// The name the menu opened with ("" when it renames nothing).
    var name: String { nameField?.original ?? "" }

    private func build() {
        titleLabel.font = Typography.bodyEmphasized
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.stringValue = name
        configure(pencil, symbol: "pencil", label: GlassMenuStrings.rename, action: #selector(startRename))
        configure(searchButton, symbol: "magnifyingglass", label: GlassMenuStrings.search, action: #selector(toggleSearch))
        queryLabel.font = Typography.body
        queryLabel.lineBreakMode = .byTruncatingHead

        if let nameField {
            nameField.commitsOnClose = !variant.nameBoxSearches
            nameField.onChange = { [weak self] text in self?.nameChanged(text) }
            nameField.onReturn = { [weak self] in self?.nameReturn() ?? false }
            nameField.onArrow = { [weak self] event in self?.onArrow(event); return true }
            if variant == .unified { nameField.placeholderString = GlassMenuStrings.nameOrSearch }
        }
        if variant == .searchBelow || variant == .searchFirst {
            let search = MenuNameField(name: "", placeholder: GlassMenuStrings.search, onRename: { _ in })
            search.commitsOnClose = false
            search.onChange = { [weak self] text in self?.setQuery(text, renames: false) }
            search.onReturn = { [weak self] in _ = self?.onSubmit(); return true }
            search.onArrow = { [weak self] event in self?.onArrow(event); return true }
            searchField = search
        }
        rebuildParts()
    }

    private func configure(_ button: NSButton, symbol: String, label: String, action: Selector) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.target = self
        button.action = action
        button.setAccessibilityLabel(label)
        button.themedToolTip = label
    }

    /// The parts the variant shows now, top down.
    private var parts: [NSView] {
        var views: [NSView] = []
        let titleRow = (variant == .searchFirst || variant == .typeToFilter) && !editingName
        if titleRow {
            views.append(titleLabel)
        } else if let nameField {
            views.append(nameField)
        }
        if variant == .typeToFilter, !query.isEmpty {
            views.append(queryLabel)
        } else if let strip, !(variant.nameBoxSearches && !query.isEmpty), !toggledToSearch {
            views.append(strip)
        }
        if let searchField { views.append(searchField) }
        return views
    }

    private func rebuildParts() {
        subviews.forEach { $0.removeFromSuperview() } // visible-only: at most five parts, every one shown
        parts.forEach(addSubview)
        let titleRow = (variant == .searchFirst || variant == .typeToFilter) && !editingName
        if titleRow, nameField != nil { addSubview(pencil) }
        if variant == .toggle, nameField != nil {
            searchButton.image = NSImage(systemSymbolName: toggledToSearch ? "xmark.circle.fill" : "magnifyingglass",
                                         accessibilityDescription: toggledToSearch ? GlassMenuStrings.endSearch : GlassMenuStrings.search)
            addSubview(searchButton)
        }
        needsLayout = true
        needsDisplay = true
    }

    /// The height the parts ask for.
    var fittingHeight: CGFloat {
        let views = parts
        guard !views.isEmpty else { return 0 }
        let heights = views.map { $0 === strip ? MenuSwatchStrip.height : Self.boxHeight }
        return Self.top + heights.reduce(0, +) + Self.gap * CGFloat(views.count - 1) + Self.bottom
    }

    /// The boxes the header draws (the name and search fields' backgrounds).
    private var boxes: [NSRect] {
        [nameField, searchField].compactMap { field in
            guard let field, field.superview === self else { return nil }
            return NSRect(x: Self.inset - 1, y: field.frame.midY - Self.boxHeight / 2, width: bounds.width - 2 * Self.inset + 2,
                          height: Self.boxHeight)
        }
    }

    override func layout() {
        super.layout()
        var y = Self.top
        let width = bounds.width - 2 * Self.inset
        for view in parts {
            let height = view === strip ? MenuSwatchStrip.height : Self.boxHeight
            if let field = view as? MenuNameField {
                let line = ceil(field.intrinsicContentSize.height)
                let leading: CGFloat = field === searchField ? 22 : MenuMetrics.highlightInset
                let trailing: CGFloat = (variant == .toggle && field === nameField) ? 26 : MenuMetrics.highlightInset
                let x = Self.inset + leading - field.textPadding
                field.frame = NSRect(x: x, y: y + floor((height - line) / 2), width: Self.inset + width - trailing - x, height: line)
            } else if view === titleLabel {
                let line = ceil(titleLabel.intrinsicContentSize.height)
                titleLabel.frame = NSRect(x: Self.inset + 2, y: y + floor((height - line) / 2), width: width - 30, height: line)
                pencil.frame = NSRect(x: Self.inset + width - 22, y: y + (height - 20) / 2, width: 22, height: 20)
            } else if view === queryLabel {
                let line = ceil(queryLabel.intrinsicContentSize.height)
                queryLabel.frame = NSRect(x: Self.inset + 22, y: y + floor((height - line) / 2), width: width - 22, height: line)
            } else {
                view.frame = NSRect(x: Self.inset, y: y, width: width, height: height)
            }
            if variant == .toggle, view === nameField {
                searchButton.frame = NSRect(x: Self.inset + width - 24, y: y + (height - 20) / 2, width: 22, height: 20)
            }
            y += height + Self.gap
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let fill = performWithTheme { Palette.textPrimary.withAlphaComponent(0.07) }
        let ink = performWithTheme { Palette.textSecondary }
        fill.setFill()
        for box in boxes {
            NSBezierPath(roundedRect: box, xRadius: Self.boxRadius, yRadius: Self.boxRadius).fill()
        }
        // The search boxes' and the query line's magnifier.
        var glyphs: [NSRect] = []
        if let searchField, searchField.superview === self { glyphs.append(searchField.frame) }
        if queryLabel.superview === self { glyphs.append(queryLabel.frame) }
        if toggledToSearch, let nameField { glyphs.append(nameField.frame) }
        guard !glyphs.isEmpty, let image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .regular)) else { return }
        let tinted = image.tinted(ink)
        for frame in glyphs {
            let size = tinted.size
            tinted.draw(in: NSRect(x: Self.inset + 6, y: frame.midY - size.height / 2, width: size.width, height: size.height))
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        titleLabel.textColor = performWithTheme { Palette.textPrimary }
        queryLabel.textColor = performWithTheme { Palette.textPrimary }
        pencil.contentTintColor = performWithTheme { Palette.textSecondary }
        searchButton.contentTintColor = performWithTheme { Palette.textSecondary }
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        viewDidChangeEffectiveAppearance()
        if isStatic { return }
        if window == nil { return menuClosed() }
        nameField?.reset()
        focusFirstBox()
    }

    /// The menu closed: the name box keeps a changed name unless Escape closed it (once per opening).
    func menuClosed() {
        if isStatic { return }
        nameField?.menuClosed(by: NSApp.currentEvent)
    }

    /// The box that takes the keys as the menu opens: search first where it is first, else the name.
    func focusFirstBox() {
        guard let window else { return }
        if variant == .searchFirst, let searchField { window.makeFirstResponder(searchField) }
        else if variant != .typeToFilter, let nameField, nameField.superview === self { window.makeFirstResponder(nameField) }
    }

    /// Whether a box has the keys (the rows' typing goes to them otherwise).
    var hasFocusedBox: Bool {
        guard let editor = window?.firstResponder as? NSTextView else { return false }
        return [nameField, searchField].contains { $0 != nil && editor.delegate === $0 }
    }

    // MARK: Search

    private func nameChanged(_ text: String) {
        if toggledToSearch { return setQuery(text, renames: false) }
        guard variant.nameBoxSearches else { return }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        setQuery(trimmed == name ? "" : trimmed, renames: true)
    }

    /// Return in the name box: a box that searches runs the lit row; the plain name box renames (its own rule).
    private func nameReturn() -> Bool {
        guard toggledToSearch || (variant.nameBoxSearches && !query.isEmpty) else { return false }
        _ = onSubmit()
        return true
    }

    private func setQuery(_ text: String, renames: Bool) {
        let before = fittingHeight
        query = text
        if variant == .typeToFilter { queryLabel.stringValue = text }
        if variant.nameBoxSearches || variant == .typeToFilter { rebuildParts() }
        onQuery(text, renames)
        if fittingHeight != before { onResize() }
    }

    /// ``MenuHeaderField/typeToFilter``: a key typed on the rows. True when it changed the query.
    func typeOnRows(_ event: NSEvent) -> Bool {
        guard variant == .typeToFilter, !editingName,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        if event.keyCode == 51 { // Delete
            guard !query.isEmpty else { return false }
            setQuery(String(query.dropLast()), renames: false)
            return true
        }
        guard let characters = event.characters, !characters.isEmpty,
              characters.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return false }
        // Space before any text picks the lit row, as on a system menu; after text it is part of the query.
        if characters == " ", query.isEmpty { return false }
        setQuery(query + characters, renames: false)
        return true
    }

    /// ⌘F on the menu: the search box (or the toggle) takes the keys. True when the variant has search.
    func beginSearch() -> Bool {
        switch variant {
        case .toggle:
            if !toggledToSearch { toggleSearch() }
            return true
        case .searchBelow, .searchFirst:
            if let searchField { window?.makeFirstResponder(searchField) }
            return true
        case .unified:
            if let nameField { window?.makeFirstResponder(nameField); nameField.currentEditor()?.selectAll(nil) }
            return true
        case .rename, .typeToFilter:
            return false
        }
    }

    /// Shows `text` typed where the variant takes a search (the gallery's searching cards).
    func showQuery(_ text: String) {
        switch variant {
        case .rename:
            nameField?.stringValue = text
        case .unified:
            nameField?.stringValue = text
            nameChanged(text)
        case .toggle:
            toggleSearch()
            nameField?.stringValue = text
            setQuery(text, renames: false)
        case .searchBelow, .searchFirst:
            searchField?.stringValue = text
            setQuery(text, renames: false)
        case .typeToFilter:
            setQuery(text, renames: false)
        }
    }

    @objc private func startRename() {
        guard let nameField else { return }
        let before = fittingHeight
        editingName = true
        rebuildParts()
        window?.makeFirstResponder(nameField)
        if fittingHeight != before { onResize() }
    }

    @objc private func toggleSearch() {
        guard let nameField else { return }
        let before = fittingHeight
        toggledToSearch.toggle()
        nameField.commitsOnClose = !toggledToSearch
        nameField.stringValue = toggledToSearch ? "" : name
        nameField.placeholderString = toggledToSearch ? GlassMenuStrings.search : name
        rebuildParts()
        window?.makeFirstResponder(nameField)
        setQuery("", renames: false)
        if fittingHeight != before { onResize() }
    }
}

private extension NSImage {
    /// The symbol drawn in `color`.
    func tinted(_ color: NSColor) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            self.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        image.isTemplate = false
        return image
    }
}
