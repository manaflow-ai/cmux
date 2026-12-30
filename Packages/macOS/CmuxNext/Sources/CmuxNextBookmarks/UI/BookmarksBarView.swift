public import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextIcons

/// The bookmarks bar under a browser pane's toolbar (bookmarks.md section 3):
/// the Bookmarks Bar's children left to right, folders as menus, an overflow
/// chevron for what does not fit, and Other Bookmarks at the trailing end
/// when it has anything. Drag an item to reorder it; drop a link to bookmark
/// it there. Frames are laid out by hand (no Auto Layout inside the bar).
public final class BookmarksBarView: NSView {
    private struct ColorKey: Equatable {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat

        init(_ color: NSColor) {
            let srgb = color.usingColorSpace(.sRGB) ?? color
            r = srgb.redComponent
            g = srgb.greenComponent
            b = srgb.blueComponent
            a = srgb.alphaComponent
        }
    }

    private struct LayoutKey: Equatable {
        let bounds: NSRect
        let itemsRevision: Int
        let hasOther: Bool
        let inset: CGFloat
        let itemHeight: CGFloat
        let smallIconSize: CGFloat
        let space1: CGFloat
        let space2: CGFloat
        let space4: CGFloat
        let maxItemWidth: CGFloat
        let bodyFont: NSFont
        let captionFont: NSFont
    }

    private struct ThemeKey: Equatable {
        let textTertiary: ColorKey
        let textSecondary: ColorKey
    }

    public static var height: CGFloat { Metrics.controlHeight + Metrics.space2 }
    static let dragType = NSPasteboard.PasteboardType("com.cmuxterm.bookmark-id")

    /// What the bar shows and does. The bar keeps it; a source holds the app weakly.
    public var source: (any BookmarksBarSource)? { didSet { reload() } }
    private var items: [BookmarkBarItemView] = []
    private var itemsRevision = 0
    private var visibleCount = 0
    private let overflow = NSButton()
    private let otherButton = NSButton()
    private let emptyLabel = ChromeLabel(labelWithString: "")
    private let dropIndicator = CALayer()
    private var menus: [BookmarkFolderMenu] = []
    private var isStale = true
    private var iconObservation: Task<Void, Never>?
    private var appliedLayoutKey: LayoutKey?
    private var appliedThemeKey: ThemeKey?
    private var appliedDropColor: ColorKey?
    private var cachedOtherWidth: (font: NSFont, width: CGFloat)?
    private var cachedEmptyLabelHeight: (font: NSFont, height: CGFloat)?
    var layoutApplyCount = 0
    var themeApplyCount = 0
    var measureOtherButtonWidth: @MainActor (NSButton) -> CGFloat = { button in
        ceil(button.intrinsicContentSize.width)
    }
    var measureEmptyLabelHeight: @MainActor (ChromeLabel) -> CGFloat = { label in
        ceil(label.intrinsicContentSize.height)
    }
    /// The current drag: whether it carries a bar item (read once per drag) and the slot its
    /// indicator shows, so a pointer move inside one slot reads no pasteboard and moves no layer.
    var barDrag: BarDrag?
    /// Shows a folder's menu at a point of a view. Tests replace it: a real menu tracks until someone dismisses it.
    var popUpMenu: @MainActor (NSMenu, NSPoint, NSView) -> Void = { menu, point, view in
        menu.popUp(positioning: nil, at: point, in: view)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        iconObservation?.cancel()
        iconObservation = nil
        applyTheme()
        guard window != nil else { return }
        if isStale { reload() }
        // task-owner: lives while the bar is in a window (cancelled above); event-driven (Observation)
        iconObservation = Task { [weak self] in
            for await landed in ObservationStream({ [weak self] in self?.source?.awaitedIconsLanded ?? false }) {
                guard let self else { return }
                if landed { reload() }
            }
        }
    }

    public override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for button in [overflow, otherButton] {
            button.isBordered = false
            button.bezelStyle = .accessoryBarAction
            button.target = self
            button.imagePosition = .imageLeading
            button.title = ""
            addSubview(button)
        }
        overflow.image = NSImage.icon(.overflowMore, size: 14)
        overflow.image?.accessibilityDescription = BookmarkStrings.moreBookmarks
        overflow.setAccessibilityLabel(BookmarkStrings.moreBookmarks)
        overflow.action = #selector(showOverflow)
        otherButton.image = NSImage.icon(.folder, size: 14)
        otherButton.title = BookmarkStrings.otherBookmarks
        otherButton.action = #selector(showOther)
        emptyLabel.stringValue = BookmarkStrings.barEmptyHint
        emptyLabel.lineBreakMode = .byTruncatingTail
        addSubview(emptyLabel)
        dropIndicator.isHidden = true
        layer?.addSublayer(dropIndicator)
        applyTheme()
        registerForDraggedTypes([Self.dragType, .URL])
        setAccessibilityElement(true)
        setAccessibilityRole(.toolbar)
        setAccessibilityLabel(BookmarkStrings.barTitle)
        setAccessibilityIdentifier("cmux.bookmarks.bar")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    nonisolated public override var isFlipped: Bool { true }

    /// Rebuilds the items from the source (the host calls it when the
    /// profile's bookmarks change). A bar not in a window (a hidden tab)
    /// rebuilds when it is shown again.
    public func reload() {
        guard window != nil else {
            isStale = true
            return
        }
        isStale = false
        itemsRevision &+= 1
        appliedLayoutKey = nil
        items.forEach { $0.removeFromSuperview() }
        items = (source?.bookmarkChildren(of: BookmarkRoot.bar.rawValue) ?? []).map { node in
            let item = BookmarkBarItemView(node: node, image: source?.favicon(for: node))
            item.onClick = { [weak self] item, event in self?.click(item, event) }
            item.onDragStart = { [weak self] item, event in self?.beginDrag(item, event) }
            item.onContextMenu = { [weak self] item in self.flatMap { $0.source?.contextMenu(for: item.node)?.themeRows(in: $0.themeScope.fullStrength) } }
            addSubview(item)
            return item
        }
        needsLayout = true
        needsDisplay = true
    }

    /// Item titles in bar order, visible first (diagnostics, `debug.bookmarks`).
    public var visibleTitles: [String] { items.prefix(visibleCount).map(\.node.displayTitle) }
    public var overflowTitles: [String] { items.dropFirst(visibleCount).map(\.node.displayTitle) }

    // MARK: Layout

    private func measuredOtherWidth(for font: NSFont) -> CGFloat {
        if let cached = cachedOtherWidth, cached.font == font { return cached.width }
        let width = measureOtherButtonWidth(otherButton)
        cachedOtherWidth = (font, width)
        return width
    }

    private func measuredEmptyLabelHeight(for font: NSFont) -> CGFloat {
        if let cached = cachedEmptyLabelHeight, cached.font == font { return cached.height }
        let height = measureEmptyLabelHeight(emptyLabel)
        cachedEmptyLabelHeight = (font, height)
        return height
    }

    public override func layout() {
        super.layout()
        let inset = Metrics.paneChromeInset
        let itemHeight = Metrics.controlHeight
        let space1 = Metrics.space1
        let space4 = Metrics.space4
        let bodyFont = Typography.body
        let captionFont = Typography.caption
        let hasOther = !(source?.bookmarkChildren(of: BookmarkRoot.other.rawValue).isEmpty ?? true)
        let key = LayoutKey(
            bounds: bounds,
            itemsRevision: itemsRevision,
            hasOther: hasOther,
            inset: inset,
            itemHeight: itemHeight,
            smallIconSize: Metrics.smallIconSize,
            space1: space1,
            space2: Metrics.space2,
            space4: space4,
            maxItemWidth: BookmarkBarItemView.maxWidth,
            bodyFont: bodyFont,
            captionFont: captionFont
        )
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        layoutApplyCount += 1

        // Items moved: a drag's indicator is placed again on its next move, even in the same slot.
        barDrag?.shownIndex = nil
        let y = (bounds.height - itemHeight) / 2
        if otherButton.font != bodyFont { otherButton.font = bodyFont }
        if overflow.font != bodyFont { overflow.font = bodyFont }
        if otherButton.isHidden != !hasOther { otherButton.isHidden = !hasOther }
        let otherWidth = hasOther ? measuredOtherWidth(for: bodyFont) + space4 : 0
        let chevronWidth = itemHeight
        var limit = bounds.width - inset - otherWidth
        var x = inset
        visibleCount = 0
        let widths = items.map(\.preferredWidth)
        let total = widths.reduce(inset) { $0 + $1 + space1 }
        if total > limit { limit -= chevronWidth }
        var fits = true
        for (item, width) in zip(items, widths) {
            fits = fits && x + width <= limit
            if item.isHidden != !fits { item.isHidden = !fits }
            guard fits else { continue }
            let itemFrame = NSRect(x: x, y: y, width: width, height: itemHeight)
            if item.frame != itemFrame { item.frame = itemFrame }
            x += width + space1
            visibleCount += 1
        }
        let overflowHidden = visibleCount == items.count
        if overflow.isHidden != overflowHidden { overflow.isHidden = overflowHidden }
        let overflowFrame = NSRect(x: x, y: y, width: chevronWidth, height: itemHeight)
        if overflow.frame != overflowFrame { overflow.frame = overflowFrame }
        let otherFrame = NSRect(x: bounds.width - inset - otherWidth, y: y, width: otherWidth, height: itemHeight)
        if otherButton.frame != otherFrame { otherButton.frame = otherFrame }
        if emptyLabel.font != captionFont { emptyLabel.font = captionFont }
        let emptyHidden = !items.isEmpty
        if emptyLabel.isHidden != emptyHidden { emptyLabel.isHidden = emptyHidden }
        if !emptyHidden {
            let labelHeight = measuredEmptyLabelHeight(for: captionFont)
            let emptyFrame = NSRect(x: inset + space4, y: (bounds.height - labelHeight) / 2,
                                    width: max(0, bounds.width - 2 * inset - otherWidth - space4), height: labelHeight)
            if emptyLabel.frame != emptyFrame { emptyLabel.frame = emptyFrame }
        }
    }

    nonisolated public override var wantsUpdateLayer: Bool { true }

    private func applyTheme() {
        performWithTheme {
            let textTertiary = Palette.textTertiary
            let textSecondary = Palette.textSecondary
            let key = ThemeKey(textTertiary: ColorKey(textTertiary), textSecondary: ColorKey(textSecondary))
            guard appliedThemeKey != key else { return }
            appliedThemeKey = key
            themeApplyCount += 1
            // No fill of its own: the browser chrome paints the toolbar's fill under the bar.
            emptyLabel.textColor = textTertiary
            otherButton.contentTintColor = textSecondary
            overflow.contentTintColor = textSecondary
        }
    }

    public override func updateLayer() {
        performWithTheme {
            let secondary = Palette.textSecondary
            let key = ColorKey(secondary)
            guard appliedDropColor != key else { return }
            appliedDropColor = key
            dropIndicator.backgroundColor = secondary.cgColor
        }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
        needsDisplay = true
    }

    // MARK: Clicks and menus

    private func click(_ item: BookmarkBarItemView, _ event: NSEvent) {
        guard let source else { return }
        if item.node.isFolder {
            let menu = BookmarkFolderMenu(source: source, folder: item.node.id, title: item.node.displayTitle)
            popUp(menu, below: item)
        } else {
            source.open(item.node, disposition: .from(event.modifierFlags, middleButton: event.type == .otherMouseUp))
        }
    }

    @objc private func showOverflow() {
        guard let source else { return }
        let hidden = items.dropFirst(visibleCount).map(\.node)
        popUp(BookmarkFolderMenu(source: source, folder: "", title: BookmarkStrings.moreBookmarks, leading: hidden, includeChildren: false),
              below: overflow)
    }

    @objc private func showOther() {
        guard let source else { return }
        popUp(BookmarkFolderMenu(source: source, folder: BookmarkRoot.other.rawValue, title: BookmarkStrings.otherBookmarks),
              below: otherButton)
    }

    private func popUp(_ folderMenu: BookmarkFolderMenu, below view: NSView) {
        menus = [folderMenu]
        folderMenu.menuNeedsUpdate(folderMenu.menu)
        // A menu is placed on its view's screen: for a view whose window is on none (not shown yet, or
        // ordered out) AppKit throws NSInternalInconsistencyException from the placement, which ends the app.
        guard view.window?.screen != nil else { return }
        popUpMenu(folderMenu.menu, CmuxPopoverAnchor.menuPoint(in: view, gap: PopupPlacement.defaultGap), view)
    }

    public override func menu(for event: NSEvent) -> NSMenu? { NSMenu.withoutSystemItems(source?.contextMenu(for: nil)?.themeRows(in: themeScope.fullStrength)) }

    // MARK: Drag and drop (BookmarksBarView+Drag)

    var barItems: [BookmarkBarItemView] { items }
    var dropLayer: CALayer { dropIndicator }
}

/// One drag over the bookmarks bar, keyed by `draggingSequenceNumber`.
struct BarDrag {
    let sequence: Int
    let isBarItem: Bool
    var shownIndex: Int?
}
