public import AppKit
import CmuxNextCompat
import CmuxNextDesign

/// The native New Tab page (Lawrence 2026-10-29: "make the new tab page in swift"): a field, the
/// Terminal | Browser | Agent switch and the dropdown under it, with no web view.
///
/// An alternative to the web page while `tabs.nativeNewTabPage` is on. AppKit
/// (plans/cmux-next/no-swiftui-DESIGN.md): the field is made with the page, so the pane can give it
/// the keyboard at once. Rows come from ``NativeNewTabModel/rows`` as values; the view keeps no
/// state but its row views.
public final class NativeNewTabView: NSView, NSTextFieldDelegate {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct ThemeKey: Equatable {
        let surface: ColorKey
        let separator: ColorKey
        let scale: CGFloat
    }

    private struct LayoutKey: Equatable {
        let size: CGSize
        let padding: CGFloat
        let spacing: CGFloat
        let inset: CGFloat
        let space2: CGFloat
        let space3: CGFloat
        let switchSize: CGSize
        let fieldHeight: CGFloat
        let rowCount: Int
    }

    /// The page's model: a prepared page adopts a tab's context through it.
    public let model: NativeNewTabModel
    private let strings = NativeNewTabStrings()
    private let kinds = NSSegmentedControl()
    private let card = NSView()
    private let glass = NSImageView()
    private let field = NSTextField()
    private let divider = NSBox()
    private var rowViews: [NativeNewTabRowView] = []
    private var shownRows: [NativeNewTabRow] = []
    // task-owner: the page's `following`, started when it joins a window and cancelled when it leaves.
    private var following: Task<Void, Never>?
    private var followingFavicons: Task<Void, Never>?
    /// Decoded favicon images by data URL, owned by this page (not a global).
    private let faviconImages = NSCache<NSString, NSImage>()
    private var appliedThemeKey: ThemeKey?
    private var appliedLayoutKey: LayoutKey?
    private var cachedFieldHeight: (font: NSFont?, height: CGFloat)?
    var onUpdateColors: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?

    /// The field's height.
    static let fieldHeight: CGFloat = 44
    /// The card's widest width.
    static let maxCardWidth: CGFloat = 640
    /// The most room above the switch.
    static let maxTopGap: CGFloat = 120

    /// Creates the page over `model`.
    /// - Parameter model: The page's state.
    public init(model: NativeNewTabModel) {
        self.model = model
        faviconImages.countLimit = 256
        faviconImages.totalCostLimit = 4 * 1024 * 1024
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        build()
        render()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The page for a pane tab.
    public static func hosted(_ model: NativeNewTabModel) -> NativeNewTabHostingView {
        let host = NativeNewTabHostingView(model: model)
        host.setAccessibilityIdentifier("cmux.nativeNewTab")
        return host
    }

    /// The page's text field, the view the pane gives the keyboard to.
    public var fieldView: NSTextField { field }

    /// The dropdown's row views, top to bottom.
    var rows: [NativeNewTabRowView] { Array(rowViews.prefix(shownRows.count)) }

    /// The Terminal | Browser | Agent switch.
    var kindControl: NSSegmentedControl { kinds }

    private func build() {
        // The pane paints under a page (``Palette/paneFill``): the page's own layer paints nothing.
        wantsLayer = true

        kinds.segmentStyle = .automatic
        kinds.trackingMode = .selectOne
        kinds.segmentCount = AgentPaneTabKind.allCases.count
        for (index, kind) in AgentPaneTabKind.allCases.enumerated() {
            kinds.setLabel(strings.title(kind), forSegment: index)
        }
        kinds.target = self
        kinds.action = #selector(kindChanged)
        kinds.setAccessibilityIdentifier("cmux.nativeNewTab.kind")

        card.wantsLayer = true
        card.layer?.cornerRadius = Metrics.surfaceCornerRadius
        card.layer?.borderWidth = 1
        card.layer?.masksToBounds = true

        glass.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        glass.contentTintColor = .secondaryLabelColor
        glass.imageScaling = .scaleProportionallyDown

        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.placeholderString = strings.placeholder
        field.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = self
        field.setAccessibilityIdentifier("cmux.nativeNewTab.field")

        divider.boxType = .separator

        for view in [glass, field, divider] as [NSView] { card.addSubview(view) }
        addSubview(kinds)
        addSubview(card)
        updateColors()
    }

    // MARK: Model

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        following?.cancel()
        followingFavicons?.cancel()
        following = nil
        followingFavicons = nil
        guard window != nil else { return }
        updateColors()
        // The page may have been adopted while out of a window: catch up, then follow the model.
        render()
        let model = model
        following = Task { [weak self] in
            // The inputs of the rows, not the rows: reading them here would rank every row once more per key.
            for await _ in ObservationStream({ _ = model.page; _ = model.text; _ = model.kind; _ = model.highlighted }) {
                guard let self, !Task.isCancelled else { return }
                self.render()
            }
        }
        followingFavicons = Task { [weak self] in
            for await _ in ObservationStream({ _ = model.faviconRevisionTick() }) {
                guard let self, !Task.isCancelled else { return }
                model.refreshFaviconPage()
                self.render()
            }
        }
    }

    /// Reads the model: the switch, the field's text (when the model changed it) and the rows.
    func render() {
        if let index = AgentPaneTabKind.allCases.firstIndex(of: model.kind), kinds.selectedSegment != index {
            kinds.selectedSegment = index
        }
        if field.stringValue != model.text { field.stringValue = model.text }
        // Set only on a change: a font write while the field is editing can touch marked (IME) text.
        let font = Typography.search
        if field.font != font {
            field.font = font
            cachedFieldHeight = nil
            appliedLayoutKey = nil
        }
        let rows = model.rows
        // The model's `selectedIndex`, from the rows read once.
        let selected = rows.isEmpty ? nil : min(model.highlighted ?? 0, rows.count - 1)
        while rowViews.count < rows.count {
            let row = NativeNewTabRowView(frame: .zero)
            rowViews.append(row)
            card.addSubview(row)
        }
        for (index, view) in rowViews.enumerated() {
            guard index < rows.count else {
                // A row out of the list holds no action and no place under the field.
                if !view.isHidden { view.isHidden = true }
                view.activate = { _ in }
                if view.frame != .zero { view.frame = .zero }
                continue
            }
            let row = rows[index]
            if view.isHidden { view.isHidden = false }
            view.show(NativeNewTabRowContent(row, strings: strings, home: model.page.home), selected: index == selected, images: faviconImages)
            view.activate = { [weak model] event in model?.activate(row, event: event) }
        }
        let dividerHidden = rows.isEmpty
        if divider.isHidden != dividerHidden { divider.isHidden = dividerHidden }
        if rows != shownRows {
            shownRows = rows
            appliedLayoutKey = nil
            needsLayout = true
        }
    }

    @objc private func kindChanged() {
        let all = AgentPaneTabKind.allCases
        guard all.indices.contains(kinds.selectedSegment) else { return }
        model.kind = all[kinds.selectedSegment]
        render()
    }

    public func controlTextDidChange(_ notification: Notification) {
        model.text = field.stringValue
        render()
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)): model.move(1)
        case #selector(NSResponder.moveUp(_:)): model.move(-1)
        // The Return key in dispatch, never another event (an accessibility confirm has none of its own).
        case #selector(NSResponder.insertNewline(_:)): model.commit(event: NSApp.currentEvent.flatMap { $0.type == .keyDown ? $0 : nil })
        default: return false
        }
        render()
        return true
    }

    // MARK: Layout

    /// The card's height: the field, then the divider and the rows when there are rows.
    private var cardHeight: CGFloat {
        let count = shownRows.count
        guard count > 0 else { return Self.fieldHeight }
        return Self.fieldHeight + 1 + 2 * Metrics.space2 + CGFloat(count) * NativeNewTabRowView.height
    }

    public override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsLayout = true }
    }

    public override var isFlipped: Bool { true }

    private func resolvedFieldHeight() -> CGFloat {
        let font = field.font
        if let cached = cachedFieldHeight, cached.font == font { return cached.height }
        let height = ceil(field.intrinsicContentSize.height)
        cachedFieldHeight = (font, height)
        return height
    }

    public override func layout() {
        super.layout()
        let padding = Metrics.space6
        let spacing = Metrics.space4
        let inset = Metrics.space4
        let space2 = Metrics.space2
        let space3 = Metrics.space3
        let switchSize = kinds.intrinsicContentSize
        let fieldHeight = resolvedFieldHeight()
        let key = LayoutKey(
            size: bounds.size,
            padding: padding,
            spacing: spacing,
            inset: inset,
            space2: space2,
            space3: space3,
            switchSize: switchSize,
            fieldHeight: fieldHeight,
            rowCount: shownRows.count
        )
        if appliedLayoutKey == key { return }
        let cardHeight = cardHeight
        // Two flexible gaps share the room left; the one above the switch stops at 120 pt.
        let room = bounds.height - 2 * padding - switchSize.height - cardHeight - 3 * spacing
        let top = padding + min(Self.maxTopGap, max(0, room / 2)) + spacing
        let kindsFrame = NSRect(x: floor((bounds.width - switchSize.width) / 2), y: top,
                                width: switchSize.width, height: switchSize.height)
        if kinds.frame != kindsFrame { kinds.frame = kindsFrame }
        let width = max(0, min(Self.maxCardWidth, bounds.width - 2 * padding))
        let cardFrame = NSRect(x: floor((bounds.width - width) / 2), y: kindsFrame.maxY + spacing, width: width, height: cardHeight)
        if card.frame != cardFrame { card.frame = cardFrame }
        layoutCard(width: width, inset: inset, space2: space2, space3: space3, fieldHeight: fieldHeight)
        appliedLayoutKey = key
        onLayoutPass?()
    }

    private func layoutCard(width: CGFloat, inset: CGFloat, space2: CGFloat, space3: CGFloat, fieldHeight: CGFloat) {
        // The card is not flipped: lay out from its top edge down.
        var y = card.bounds.height - Self.fieldHeight
        let glassFrame = NSRect(x: inset, y: y + (Self.fieldHeight - 16) / 2, width: 16, height: 16)
        if glass.frame != glassFrame { glass.frame = glassFrame }
        let fieldX = glassFrame.maxX + space3
        let fieldFrame = NSRect(x: fieldX, y: y + floor((Self.fieldHeight - fieldHeight) / 2),
                                width: max(0, width - fieldX - inset), height: fieldHeight)
        if field.frame != fieldFrame { field.frame = fieldFrame }
        guard !shownRows.isEmpty else { return }
        y -= 1
        let dividerFrame = NSRect(x: 0, y: y, width: width, height: 1)
        if divider.frame != dividerFrame { divider.frame = dividerFrame }
        y -= space2
        for row in rows {
            y -= NativeNewTabRowView.height
            let rowFrame = NSRect(x: 0, y: y, width: width, height: NativeNewTabRowView.height)
            if row.frame != rowFrame { row.frame = rowFrame }
        }
    }

    // MARK: Appearance

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateColors()
    }

    /// The card in the theme's colors: the surface, edged by the separator (a theme change re-runs it).
    private func updateColors() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let surface = Palette.surfaceBackground
            let separator = Palette.separator
            let key: ThemeKey?
            if let surfaceKey = ColorKey(surface), let separatorKey = ColorKey(separator) {
                key = ThemeKey(surface: surfaceKey, separator: separatorKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key { return }
            card.layer?.backgroundColor = surface.cgColor
            card.layer?.borderColor = separator.cgColor
            appliedThemeKey = key
            onUpdateColors?()
        }
    }
}
