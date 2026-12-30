import AppKit
import CmuxNextDesign
import QuartzCore

/// The Cmd-K Actions panel, as Yab's (yab-palette-spec.md 7, Raycast's Action Panel): 350 pt wide, corner 18, over
/// the foot's pill at the card's bottom right. The selected row's title on top (12, muted), then every command of the
/// row, 36 pt each with its icon, title and keys (↩ on the first), a line where a destructive run starts or ends, and
/// under a line the filter's row ("Search actions…"), which typing fills. Rebuilt when it opens or its filter
/// changes (a handful of rows), so it needs no reuse.
final class PaletteActionsMenuView: NSView {
    struct LayoutKey: Equatable {
        let bounds: CGRect
        let contentGeneration: Int
        let scale: CGFloat
        let menuRadius: CGFloat
        let titleFont: NSFont?
        let emptyFont: NSFont?
        let filterFont: NSFont?
    }

    struct ColorsKey: Equatable {
        let separator: CGColor
        let caret: CGColor
        let windowBackground: CGColor
        let isDark: Bool
        let reduceTransparency: Bool
        let scale: CGFloat
        let groupLineCount: Int
    }

    var onRun: ((Int) -> Void)?
    /// The pointer moved onto the row at this index: the selection follows it.
    var onHover: ((Int) -> Void)?
    /// A press off the rows (the filter's row, the title): typing goes on into the filter.
    var onFocusFilter: (() -> Void)?

    /// The panel's material: glass, or opaque under Reduce Transparency.
    let glass = Glass.makeMenuPanel(cornerRadius: PaletteLayout.actionsMenuCornerRadius)
    private let content = FlippedView()
    private let title = PaletteText.label(PaletteLayout.headerFont, tone: .secondary)
    private let filter = PaletteText.label(PaletteLayout.rowFont, tone: .tertiary)
    /// Shown in the one row a filter that matches nothing keeps, instead of a blank row.
    private let empty = PaletteText.label(PaletteLayout.rowFont, tone: .secondary)
    private let separator = NSView()
    /// The filter's caret: the system's insertion point, so it blinks as a text field's does. It stands after the
    /// typed text, or before the placeholder when nothing is typed. Typing reaches the filter through the palette's
    /// keys (`PaletteKeyMap`), so the panel draws the caret the search field would.
    private let caret = NSTextInsertionIndicator()
    private var filterText = ""
    private var contentGeneration = 0
    private var cachedFilterWidth: (text: String, font: NSFont, width: CGFloat)?
    private(set) var appliedLayoutKey: LayoutKey?
    private(set) var appliedColorsKey: ColorsKey?
    var measureFilterWidth: @MainActor (String, NSFont) -> CGFloat = { text, font in
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }
    private var rowViews: [PaletteMenuRow] = []
    /// The lines between a destructive run and the rows around it, each under the row index it follows.
    private var groupLines: [(after: Int, view: NSView)] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        glass.translatesAutoresizingMaskIntoConstraints = true
        glass.contentView.addSubview(content)
        separator.wantsLayer = true
        empty.stringValue = PaletteStrings.noActions
        caret.displayMode = .automatic
        [title, separator, filter, empty, caret].forEach(content.addSubview)
        addSubview(glass)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// The corner the panel grows from: its bottom trailing corner, over the foot's pill
    /// (layer coordinates, origin at the bottom left).
    var scalePivot: CGPoint { CGPoint(x: bounds.width, y: 0) }

    /// The panel's contents scaled about `scalePivot`, for its layer's
    /// `sublayerTransform`.
    func scaled(_ scale: CGFloat) -> CATransform3D {
        guard let layer else { return CATransform3DIdentity }
        return Motion.scale(scale, about: scalePivot, in: layer)
    }

    /// The row indexes after which a line divides a destructive run from the rows around it.
    static func groupBreaks(_ commands: [PaletteCommand]) -> [Int] {
        guard commands.count > 1 else { return [] }
        return (0..<(commands.count - 1)).filter { commands[$0].isDestructive != commands[$0 + 1].isDestructive }
    }

    /// One group line's room: 4 above, the line, 4 below.
    static var groupLineHeight: CGFloat { PaletteLayout.actionsMenuDividerPadding * 2 + Metrics.dividerThickness }

    /// Height the panel wants for `state`.
    static func height(for state: PaletteActionsMenuState) -> CGFloat {
        let commands = state.visibleCommands
        let rows = CGFloat(max(1, commands.count))
        return PaletteLayout.actionsMenuSubjectHeight + rows * PaletteLayout.actionsMenuRowHeight
            + CGFloat(groupBreaks(commands).count) * groupLineHeight
            + PaletteLayout.actionsMenuDividerPadding + Metrics.dividerThickness + PaletteLayout.actionsMenuSearchHeight
    }

    /// `alternateID`: the row's Cmd-Return command, `closeID`: its Cmd-W command; each shows its keys.
    func update(_ state: PaletteActionsMenuState, alternateID: String?, closeID: String? = nil) {
        if title.stringValue != state.itemTitle { title.stringValue = state.itemTitle }
        let nextFilter = state.filter.isEmpty ? PaletteStrings.searchActionsPlaceholder : state.filter
        if filter.stringValue != nextFilter { filter.stringValue = nextFilter }
        let nextTone: PaletteText.Tone = state.filter.isEmpty ? .tertiary : .primary
        if filter.tone != nextTone { filter.tone = nextTone }
        filterText = state.filter
        rowViews.forEach { $0.removeFromSuperview() }
        groupLines.forEach { $0.view.removeFromSuperview() }
        let commands = state.visibleCommands
        let hideEmpty = !commands.isEmpty
        if empty.isHidden != hideEmpty { empty.isHidden = hideEmpty }
        rowViews = commands.enumerated().map { index, command in
            let keycaps: [String]? = if index == 0 && state.filter.isEmpty {
                ["↩"]
            } else if command.id == alternateID {
                ["⌘", "↩"]
            } else if command.id == closeID {
                ["⌘", "W"]
            } else {
                nil
            }
            let row = PaletteMenuRow(command: command, keycaps: keycaps, isSelected: index == state.selectedIndex)
            row.onPress = { [weak self] event in self?.track(event) }
            row.onHover = { [weak self] in self?.onHover?(index) }
            content.addSubview(row)
            return row
        }
        groupLines = Self.groupBreaks(commands).map { index in
            let line = NSView()
            line.wantsLayer = true
            content.addSubview(line)
            return (after: index, view: line)
        }
        contentGeneration &+= 1
        appliedColorsKey = nil
        needsLayout = true
    }

    private func place(_ view: NSView, _ rect: NSRect) { if view.frame != rect { view.frame = rect } }

    override func layout() {
        super.layout()
        let menuRadius = PaletteLayout.actionsMenuCornerRadius
        let layoutKey = LayoutKey(
            bounds: bounds, contentGeneration: contentGeneration,
            scale: window?.backingScaleFactor ?? 2, menuRadius: menuRadius,
            titleFont: title.font, emptyFont: empty.font, filterFont: filter.font
        )
        if appliedLayoutKey == layoutKey {
            applyColors()
            return
        }
        place(glass, bounds)
        if glass.cornerRadius != menuRadius { glass.cornerRadius = menuRadius }
        place(content, CGRect(origin: .zero, size: glass.bounds.size))
        // The list's side padding (8) and a row's own (8): text and icons 16 from the panel's edge.
        let inset = PaletteLayout.listInset, padding = PaletteLayout.horizontalPadding, rowHeight = PaletteLayout.actionsMenuRowHeight
        let titleInset = PaletteText.textInset(title), titleHeight = PaletteText.height(title)
        place(title, content.pixelAligned(NSRect(x: padding - titleInset, y: PaletteLayout.actionsMenuSubjectTop,
                                                 width: bounds.width - 2 * padding + titleInset * 2, height: titleHeight)))
        var y = PaletteLayout.actionsMenuSubjectHeight
        let emptyHeight = PaletteText.height(empty), emptyInset = PaletteText.textInset(empty)
        place(empty, content.pixelAligned(NSRect(x: padding - emptyInset, y: y + (rowHeight - emptyHeight) / 2,
                                                 width: bounds.width - 2 * padding + emptyInset * 2, height: emptyHeight)))
        if rowViews.isEmpty { y += rowHeight }
        let lineHeight = Self.groupLineHeight
        var groupCursor = 0
        for (index, row) in rowViews.enumerated() {
            place(row, NSRect(x: inset, y: y, width: bounds.width - 2 * inset, height: rowHeight))
            y += rowHeight
            if groupCursor < groupLines.count, groupLines[groupCursor].after == index {
                place(groupLines[groupCursor].view, NSRect(x: inset, y: y + PaletteLayout.actionsMenuDividerPadding,
                                                           width: bounds.width - 2 * inset, height: Metrics.dividerThickness))
                groupCursor += 1
                y += lineHeight
            }
        }
        y += PaletteLayout.actionsMenuDividerPadding
        place(separator, NSRect(x: 0, y: y, width: bounds.width, height: Metrics.dividerThickness))
        applyColors()
        y += Metrics.dividerThickness
        let filterHeight = PaletteText.height(filter), filterInset = PaletteText.textInset(filter)
        place(filter, content.pixelAligned(NSRect(x: padding - filterInset, y: y + (PaletteLayout.actionsMenuSearchHeight - filterHeight) / 2,
                                                  width: bounds.width - 2 * padding + filterInset * 2, height: filterHeight)))
        let font = filter.font ?? PaletteLayout.rowFont
        let typed: CGFloat
        if filterText.isEmpty {
            typed = 0
        } else if let cached = cachedFilterWidth, cached.text == filterText, cached.font == font {
            typed = cached.width
        } else {
            let measured = measureFilterWidth(filterText, font)
            cachedFilterWidth = (filterText, font, measured)
            typed = measured
        }
        let caretHeight = ceil(font.ascender - font.descender)
        place(caret, content.pixelAligned(NSRect(x: padding + typed - 1, y: filter.frame.midY - caretHeight / 2,
                                                 width: 2, height: caretHeight)))
        appliedLayoutKey = layoutKey
    }

    override func mouseDown(with event: NSEvent) {
        onFocusFilter?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
        applyColors()
    }

    /// A press on a row: the selection follows a drag and the release runs the row it ends on.
    private func track(_ event: NSEvent) {
        PalettePress.track(event, in: content, row: { point in
            self.rowViews.firstIndex { $0.frame.contains(point) }
        }, select: { index in
            self.onHover?(index)
        }, release: { index in
            self.onRun?(index)
        })
    }

    private func applyColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let reduceTransparency = ReduceTransparency.shared.isEnabled
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let separatorCG = Palette.separator.cgColor
            let caretColor = Palette.caret
            let key = ColorsKey(
                separator: separatorCG, caret: caretColor.cgColor,
                windowBackground: Palette.windowBackground.cgColor,
                isDark: isDark, reduceTransparency: reduceTransparency,
                scale: scale, groupLineCount: groupLines.count
            )
            guard appliedColorsKey != key else { return }
            glass.applyTheme()
            // Yab's seam (ink 0.08): the theme's separator.
            if separator.layer?.backgroundColor != separatorCG { separator.layer?.backgroundColor = separatorCG }
            if caret.color != caretColor { caret.color = caretColor }
            for entry in groupLines where entry.view.layer?.backgroundColor != separatorCG {
                entry.view.layer?.backgroundColor = separatorCG
            }
            appliedColorsKey = key
        }
    }
}

/// One command row in the Actions panel: 36 pt, its icon (a 16 pt glyph in the ink) 8 in, its title 12 after it,
/// its keys at the right end with at least 16 before them; the selected one on the selection fill, corner 10. A
/// destructive command draws in the theme's danger red.
final class PaletteMenuRow: NSView {
    struct PaintKey: Equatable {
        let isSelected: Bool
        let isDestructive: Bool
        let ink: CGColor
        let background: CGColor?
    }

    struct LayoutKey: Equatable {
        let bounds: CGRect
        let cornerRadius: CGFloat
        let keysHidden: Bool
        let keysSize: CGSize
        let labelFont: NSFont?
        let scale: CGFloat
    }

    var onPress: ((NSEvent) -> Void)?
    var onHover: (() -> Void)?
    private let icon = NSImageView()
    private let label = PaletteText.label(PaletteLayout.rowFont, tone: nil)
    private let keys = PaletteKeycapsView()
    private let isSelected: Bool
    private let isDestructive: Bool
    private let cornerRadius: CGFloat?
    private var hoverArea: NSTrackingArea?
    private(set) var appliedPaintKey: PaintKey?
    private(set) var appliedLayoutKey: LayoutKey?

    init(command: PaletteCommand, keycaps: [String]?, isSelected: Bool, cornerRadius: CGFloat? = nil) {
        self.isSelected = isSelected
        isDestructive = command.isDestructive
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        icon.image = PaletteText.symbol(command.symbol ?? "command", size: PaletteLayout.menuSymbolPointSize)
        icon.imageScaling = .scaleProportionallyDown
        label.stringValue = command.title
        keys.keycaps = keycaps ?? []
        keys.isHidden = keycaps == nil
        [icon, label, keys].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    nonisolated override var isFlipped: Bool { true }

    override func mouseDown(with event: NSEvent) {
        onPress?(event)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // Its own area only: removing every area also dropped AppKit's tool-tip areas.
        keepVisibleRectTrackingArea(&hoverArea, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways])
    }

    override func mouseEntered(with event: NSEvent) {
        onHover?()
    }

    override func mouseMoved(with event: NSEvent) {
        onHover?()
    }

    override func draw(_ dirtyRect: NSRect) {}

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    private func applyColors() {
        // The icon takes its label's ink, as a native menu row's does.
        performWithTheme {
            let ink = isDestructive ? Palette.danger : Palette.textPrimary
            let background = isSelected ? Palette.selectionFill.cgColor : nil
            let key = PaintKey(isSelected: isSelected, isDestructive: isDestructive, ink: ink.cgColor, background: background)
            guard appliedPaintKey != key else { return }
            if icon.contentTintColor != ink { icon.contentTintColor = ink }
            if label.textColor != ink { label.textColor = ink }
            if layer?.backgroundColor != background { layer?.backgroundColor = background }
            appliedPaintKey = key
        }
    }

    override func layout() {
        super.layout()
        let maxRadius = min(bounds.width, bounds.height) / 2
        let nextRadius = min(cornerRadius ?? PaletteLayout.actionsMenuRowCornerRadius, maxRadius)
        let keysSize = keys.isHidden ? .zero : keys.intrinsicContentSize
        let layoutKey = LayoutKey(bounds: bounds, cornerRadius: nextRadius, keysHidden: keys.isHidden,
                                  keysSize: keysSize, labelFont: label.font, scale: window?.backingScaleFactor ?? 2)
        guard appliedLayoutKey != layoutKey else { return }
        if layer?.cornerRadius != nextRadius { layer?.cornerRadius = nextRadius }
        let padding = PaletteLayout.listInset, glyph = PaletteLayout.actionsMenuGlyph
        let iconFrame = pixelAligned(NSRect(x: padding, y: (bounds.height - glyph) / 2, width: glyph, height: glyph))
        if icon.frame != iconFrame { icon.frame = iconFrame }
        var right = bounds.maxX - padding
        if !keys.isHidden {
            right -= keysSize.width
            let kFrame = pixelAligned(NSRect(x: right, y: (bounds.height - keysSize.height) / 2, width: keysSize.width, height: keysSize.height))
            if keys.frame != kFrame { keys.frame = kFrame }
            right -= PaletteLayout.actionsMenuSpacer
        }
        let inset = PaletteText.textInset(label), x = iconFrame.maxX + PaletteLayout.iconGap, height = PaletteText.height(label)
        let lFrame = pixelAligned(NSRect(x: x - inset, y: (bounds.height - height) / 2, width: max(0, right - x + inset * 2), height: height))
        if label.frame != lFrame { label.frame = lFrame }
        appliedLayoutKey = layoutKey
    }
}

/// Top-left origin container.
final class FlippedView: NSView {
    nonisolated override var isFlipped: Bool { true }
}
