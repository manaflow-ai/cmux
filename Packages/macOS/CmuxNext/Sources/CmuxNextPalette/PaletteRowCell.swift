import CmuxAgentBrands
import AppKit
import CmuxNextDesign

/// Row background: the selected row's soft rounded fill (Yab: ink 0.08, corner 10, continuous; here the theme's
/// selection fill) and the hovered row's lighter one, never the system accent. A fill layer under the cell; nothing
/// fades (Yab's selection has no motion).
final class PaletteTableRowView: NSTableRowView {
    let fill = CALayer()

    override func prepareForReuse() {
        super.prepareForReuse()
        dropPendingFade()
    }

    /// Kept for the list's in-place updates: no hover fades, so there is nothing to drop.
    func dropPendingFade() {}

    var isPaletteSelected = false {
        didSet { if isPaletteSelected != oldValue { needsDisplay = true } }
    }

    /// The table's selection only tells VoiceOver which row is selected (`syncTableSelection`);
    /// the row's text keeps its own colors.
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    var isHovered = false {
        didSet { if isHovered != oldValue { needsDisplay = true } }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        fill.cornerRadius = PaletteLayout.rowCornerRadius
        fill.cornerCurve = .continuous
        fill.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
        fill.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.insertSublayer(fill, at: 0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// A pointer hover change. `animated` is ignored: the highlight moves in the same frame.
    func setHovered(_ hovered: Bool, animated: Bool) {
        isHovered = hovered
    }

    struct LayoutKey: Equatable { let bounds: NSRect, inset: CGFloat, radius: CGFloat }
    private(set) var appliedLayoutKey: LayoutKey?
    override func layout() {
        super.layout()
        let inset = PaletteLayout.listInset, radius = PaletteLayout.rowCornerRadius
        let key = LayoutKey(bounds: bounds, inset: inset, radius: radius)
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        let nextFrame = bounds.insetBy(dx: inset, dy: 0)
        if fill.frame != nextFrame { fill.frame = nextFrame }
        if fill.cornerRadius != radius { fill.cornerRadius = radius }
    }

    override func drawBackground(in dirtyRect: NSRect) {
        performWithTheme {
            let color = isPaletteSelected ? Palette.selectionFill : isHovered ? Palette.hoverFill : nil
            ChromeHover.paint(fill, color, animated: false)
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {}
}

/// One reusable result row, on Yab's grid (yab-palette-spec.md 3 and 5): the icon in a 22 pt tile 16 from the
/// card's edge, the title 12 after it with its detail on the same line, then at the right end, 16 from the edge,
/// the kind label or the shortcut's plates. Laid out by hand; configured, never rebuilt.
final class PaletteRowCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("palette.row")

    /// The icon's well: a 22 pt tile, corner 5, a faint fill and rim (Yab's IconWell). Hidden behind a favicon or a swatch.
    private let tile = NSView()
    private let icon = NSImageView()
    let swatch = PaletteSwatchView()
    private let title = PaletteText.label(PaletteLayout.rowFont, tone: nil)
    let subtitle = PaletteText.label(PaletteLayout.rowFont, tone: .secondary)
    private let accessory = PaletteText.label(PaletteLayout.rowFont, tone: .secondary)
    private let keycaps = PaletteKeycapsView()
    /// An on/off command's state (``PaletteItem/toggleState``), left of the keycaps.
    let toggleBadge = PaletteToggleBadgeView()
    private struct SymbolKey: Hashable { let name: String, size: CGFloat }
    private struct ColorKey: Equatable {
        let red, green, blue, alpha: CGFloat
        init(_ c: NSColor) { red = c.redComponent; green = c.greenComponent; blue = c.blueComponent; alpha = c.alphaComponent }
    }
    private struct TitleRenderKey: Equatable {
        let text: String, highlights: [Int], baseFont: NSFont, emphasizedFont: NSFont, primary: ColorKey
    }
    private struct SubtitleRenderKey: Equatable {
        let text: String, highlights: [Int], font: NSFont, primary: ColorKey, secondary: ColorKey
    }
    private static let symbolCacheLimit = 32
    private var symbolName: String?
    private var cachedSymbols: [SymbolKey: NSImage] = [:]
    private var renderedTitleKey: TitleRenderKey?
    private var renderedSubtitleKey: SubtitleRenderKey?
    private var subtitleIsAttributed = false
    var resolveSymbol: @MainActor (String, CGFloat) -> NSImage? = { PaletteText.symbol($0, size: $1) }
    var buildHighlightedTitle: @MainActor (String, [Int], NSFont?) -> NSAttributedString = { PaletteRowCell.highlighted($0, $1, face: $2) }
    var buildHighlightedSubtitle: @MainActor (String, [Int]) -> NSAttributedString = { PaletteRowCell.highlightedSubtitle($0, $1) }
    private var titleText = ""
    private var titleFace: NSFont?
    private var highlights: [Int] = []
    private var subtitleText = ""
    private var subtitleHighlights: [Int] = []
    private var isSelected = false
    private var swatches: [ThemeRGB] = []
    private var ball: PaletteBall?
    /// The icon is a page's favicon: drawn as is, 18 pt with rounded corners, with no tile.
    private var showsFavicon = false
    /// The favicon is a picture that fills the tile (``PaletteItem/imageFillsTile``).
    private var imageFillsTile = false
    struct LayoutKey: Equatable {
        let bounds: NSRect, scale: CGFloat, iconBox: CGFloat, iconGap: CGFloat, gutter: CGFloat, trailingInset: CGFloat
        let tileCornerRadius: CGFloat, faviconSize: CGFloat, faviconCornerRadius: CGFloat, rowFont: NSFont
        let showsFavicon: Bool, imageFillsTile: Bool, flags: UInt8, layoutVersion: Int
    }
    struct WellPaintKey: Equatable { let primary: CGColor, hoverFill: CGColor, separator: CGColor }
    private var layoutVersion = 0
    private(set) var appliedLayoutKey: LayoutKey?
    private(set) var appliedWellPaintKey: WellPaintKey?

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        tile.wantsLayer = true
        tile.layer?.cornerCurve = .continuous
        icon.imageScaling = .scaleProportionallyDown
        icon.wantsLayer = true
        icon.layer?.cornerCurve = .continuous
        // Its text's right end is the row's right edge, where a key would end.
        accessory.alignment = .right
        subtitle.lineBreakMode = .byTruncatingTail
        [tile, icon, swatch, title, subtitle, accessory, toggleBadge, keycaps].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(_ row: PaletteRow, isSelected: Bool) {
        let item = row.item
        let glyph = PaletteLayout.tileGlyph
        let iconKey = (item.image.map { "image:\(ObjectIdentifier($0).hashValue):\(item.imageFillsTile)" } ?? item.brand.map { "brand:\($0)" } ?? item.symbol)
            .map { "\($0)@\(glyph)" }
        if symbolName != iconKey {
            symbolName = iconKey
            // A page's favicon draws as is; an agent row draws its brand mark as a template,
            // tinted like the symbols.
            let favicon = item.imageFillsTile ? PaletteLayout.iconBox : PaletteLayout.faviconSize
            let nextImage = item.image.map { NSImage(cgImage: $0, size: NSSize(width: favicon, height: favicon)) }
                ?? item.brand.flatMap { AgentBrandCatalog.templateImage(brand: $0, size: glyph) }
                ?? cachedSymbol(item.symbol ?? "command", size: PaletteLayout.tileSymbolPointSize)
            icon.image = nextImage
            if nextImage == nil { symbolName = nil }
        }
        showsFavicon = item.image != nil
        imageFillsTile = item.imageFillsTile
        swatches = item.swatches
        ball = item.ball
        let drawsColor = !item.swatches.isEmpty || item.ball != nil
        if swatch.isHidden != !drawsColor { swatch.isHidden = !drawsColor }
        if icon.isHidden != drawsColor { icon.isHidden = drawsColor }
        if tile.isHidden != (drawsColor || showsFavicon) { tile.isHidden = drawsColor || showsFavicon }
        self.isSelected = isSelected
        titleText = item.title
        titleFace = item.fontFamily.flatMap { PaletteFontFaces.shared.font(family: $0, size: PaletteLayout.rowFont.pointSize) }
        highlights = row.highlights
        // A reused cell can come from before a text size change.
        title.refreshFont()
        subtitle.refreshFont()
        accessory.refreshFont()
        subtitleText = item.subtitle ?? ""
        subtitleHighlights = item.subtitleHighlights
        // A snippet keeps its start, where its words are; a path keeps both ends.
        let nextBreak: NSLineBreakMode = subtitleHighlights.isEmpty ? .byTruncatingMiddle : .byTruncatingTail
        if subtitle.lineBreakMode != nextBreak { subtitle.lineBreakMode = nextBreak }
        if subtitle.isHidden != (item.subtitle == nil) { subtitle.isHidden = item.subtitle == nil }
        applyColors()
        let kind = item.accessory ?? (item.keycaps == nil && item.toggleState == nil ? Self.kindLabel(for: item) : nil)
        let kindText = kind ?? ""
        if accessory.stringValue != kindText { accessory.stringValue = kindText }
        if accessory.isHidden != (kind == nil) { accessory.isHidden = kind == nil }
        let nextKeycaps = item.keycaps ?? []
        if keycaps.keycaps != nextKeycaps { keycaps.keycaps = nextKeycaps }
        if keycaps.isHidden != (item.keycaps == nil) { keycaps.isHidden = item.keycaps == nil }
        let toggleStyle = PaletteTunables.toggleStyle.value
        if toggleBadge.style != toggleStyle { toggleBadge.style = toggleStyle }
        let nextOn = item.toggleState ?? false
        if toggleBadge.isOn != nextOn { toggleBadge.isOn = nextOn }
        let toggleHidden = item.toggleState == nil || !toggleStyle.drawsBadge
        if toggleBadge.isHidden != toggleHidden { toggleBadge.isHidden = toggleHidden }
        let nextAlpha: CGFloat = item.isEnabled ? 1 : 0.4
        if alphaValue != nextAlpha { alphaValue = nextAlpha }
        setAccessibilityLabel(item.title)
        setAccessibilityValue(item.toggleState.map { $0 ? PaletteStrings.on : PaletteStrings.off })
        layoutVersion &+= 1; appliedLayoutKey = nil
        needsLayout = true
    }

    /// What kind of row `item` is, from its id: a command, a setting, a workspace or a tab. Nil for any other row.
    static func kindLabel(for item: PaletteItem) -> String? {
        let id = item.id
        if id.hasPrefix("action:") { return PaletteStrings.kindCommand }
        if id.hasPrefix("setting:") { return PaletteStrings.kindSetting }
        if id.hasPrefix("workspace:") { return PaletteStrings.kindWorkspace }
        if id.hasPrefix("tab:") { return PaletteStrings.kindTab }
        return nil
    }

    func setSelected(_ selected: Bool) {
        isSelected = selected
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func cachedSymbol(_ name: String, size: CGFloat) -> NSImage? {
        let key = SymbolKey(name: name, size: size)
        if let cached = cachedSymbols[key] { return cached }
        guard let image = resolveSymbol(name, size) else { return nil }
        if cachedSymbols.count >= Self.symbolCacheLimit { cachedSymbols.removeAll(keepingCapacity: true) }
        cachedSymbols[key] = image
        return image
    }

    private func applyColors() {
        performWithTheme {
            let primary = Palette.textPrimary, hoverCG = Palette.hoverFill.cgColor, sepCG = Palette.separator.cgColor
            let wellKey = WellPaintKey(primary: primary.cgColor, hoverFill: hoverCG, separator: sepCG)
            if appliedWellPaintKey != wellKey || tile.layer?.backgroundColor != hoverCG || tile.layer?.borderColor != sepCG {
                appliedWellPaintKey = wellKey; icon.contentTintColor = primary
                if tile.layer?.backgroundColor != hoverCG { tile.layer?.backgroundColor = hoverCG }
                if tile.layer?.borderColor != sepCG { tile.layer?.borderColor = sepCG }
            }
            var resolvedPrimary: NSColor?, resolvedSecondary: NSColor?
            effectiveAppearance.performAsCurrentDrawingAppearance {
                resolvedPrimary = primary.usingColorSpace(.extendedSRGB)
                resolvedSecondary = Palette.textSecondary.usingColorSpace(.extendedSRGB)
            }
            let baseFont = titleFace ?? PaletteLayout.rowFont
            let emphasizedFont = titleFace ?? PaletteLayout.rowEmphasizedFont
            let titleKey = resolvedPrimary.map {
                TitleRenderKey(text: titleText, highlights: highlights, baseFont: baseFont, emphasizedFont: emphasizedFont, primary: ColorKey($0))
            }
            if titleKey == nil || renderedTitleKey != titleKey || title.attributedStringValue.string != titleText {
                title.attributedStringValue = buildHighlightedTitle(titleText, highlights, titleFace)
                renderedTitleKey = titleKey
            }
            if subtitleHighlights.isEmpty {
                renderedSubtitleKey = nil
                if subtitleIsAttributed || subtitle.stringValue != subtitleText {
                    subtitle.stringValue = subtitleText
                    subtitleIsAttributed = false
                }
            } else {
                let rowFont = PaletteLayout.rowFont
                let subKey = resolvedPrimary.flatMap { p in
                    resolvedSecondary.map { s in
                        SubtitleRenderKey(text: subtitleText, highlights: subtitleHighlights, font: rowFont, primary: ColorKey(p), secondary: ColorKey(s))
                    }
                }
                if subKey == nil || renderedSubtitleKey != subKey || subtitle.attributedStringValue.string != subtitleText {
                    subtitle.attributedStringValue = buildHighlightedSubtitle(subtitleText, subtitleHighlights)
                    renderedSubtitleKey = subKey
                    subtitleIsAttributed = true
                }
            }
            swatch.colors = ball.map { [$0.color.ballRGB] } ?? swatches
        }
    }

    private func place(_ view: NSView, _ rect: NSRect) { if view.frame != rect { view.frame = rect } }

    override func layout() {
        super.layout()
        let box = PaletteLayout.iconBox, gap = PaletteLayout.iconGap, gutter = PaletteLayout.gutter, trailing = PaletteLayout.trailingInset
        let tileRadius = PaletteLayout.tileCornerRadius, favSize = PaletteLayout.faviconSize, favRadius = PaletteLayout.faviconCornerRadius
        let flags: UInt8 = (keycaps.isHidden ? 1 : 0) | (toggleBadge.isHidden ? 2 : 0) | (accessory.isHidden ? 4 : 0) | (subtitle.isHidden ? 8 : 0)
        let key = LayoutKey(bounds: bounds, scale: window?.backingScaleFactor ?? 2, iconBox: box, iconGap: gap, gutter: gutter,
                            trailingInset: trailing, tileCornerRadius: tileRadius, faviconSize: favSize, faviconCornerRadius: favRadius,
                            rowFont: PaletteLayout.rowFont, showsFavicon: showsFavicon, imageFillsTile: imageFillsTile, flags: flags, layoutVersion: layoutVersion)
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        let midY = bounds.midY, slot = pixelAligned(NSRect(x: gutter, y: midY - box / 2, width: box, height: box))
        place(tile, slot)
        if tile.layer?.cornerRadius != tileRadius { tile.layer?.cornerRadius = tileRadius }
        if tile.layer?.borderWidth != 0.5 { tile.layer?.borderWidth = 0.5 }
        if showsFavicon {
            let side = imageFillsTile ? slot.width : favSize
            place(icon, pixelAligned(NSRect(x: slot.midX - side / 2, y: slot.midY - side / 2, width: side, height: side)))
            let iconRadius = imageFillsTile ? tileRadius : favRadius
            if icon.layer?.cornerRadius != iconRadius { icon.layer?.cornerRadius = iconRadius }
            if icon.layer?.masksToBounds != true { icon.layer?.masksToBounds = true }
        } else {
            place(icon, slot)
            if icon.layer?.cornerRadius != 0 { icon.layer?.cornerRadius = 0 }
            if icon.layer?.masksToBounds != false { icon.layer?.masksToBounds = false }
        }
        place(swatch, slot)
        // Keys and kind labels end on the panel's one right edge, the field's hint's too.
        var right = bounds.maxX - trailing
        if !keycaps.isHidden {
            let size = keycaps.intrinsicContentSize; right -= size.width
            place(keycaps, pixelAligned(NSRect(x: right, y: midY - size.height / 2, width: size.width, height: size.height)))
            right -= gap
        }
        if !toggleBadge.isHidden {
            let size = toggleBadge.intrinsicContentSize; right -= size.width
            place(toggleBadge, pixelAligned(NSRect(x: right, y: midY - size.height / 2, width: size.width, height: size.height)))
            right -= gap
        }
        if !accessory.isHidden {
            let width = min(PaletteText.fittingWidth(accessory), bounds.width / 4)
            // The cell draws its text inset from the frame; the frame goes past the edge by that inset.
            let inset = PaletteText.textInset(accessory)
            place(accessory, centered(x: right + inset - width, width: width, field: accessory))
            right -= width - inset * 2 + gap
        }
        // The text's ink starts 12 after the tile (x 50 at Default): the frame starts its cell's inset before that.
        let left = slot.maxX + gap, titleInset = PaletteText.textInset(title)
        let titleWidth = min(PaletteText.fittingWidth(title), max(0, right - left + titleInset * 2))
        place(title, centered(x: left - titleInset, width: titleWidth, field: title))
        if !subtitle.isHidden {
            let subtitleInset = PaletteText.textInset(subtitle)
            let x = title.frame.maxX - titleInset + gap - subtitleInset
            place(subtitle, centered(x: x, width: max(0, right + subtitleInset - x), field: subtitle))
        }
    }

    private func centered(x: CGFloat, width: CGFloat, field: NSTextField) -> NSRect {
        let height = PaletteText.height(field)
        return pixelAligned(NSRect(x: x, y: (bounds.height - height) / 2, width: width, height: height))
    }

    /// A subtitle snippet with the words it was found by in full label color and a heavier weight,
    /// the rest in the subtitle's own tone. theme-scoped: called inside `performWithTheme`.
    private static func applyHighlightRuns(to result: NSMutableAttributedString, text: String, positions: [Int],
                                           attributes: [NSAttributedString.Key: Any]) {
        let wanted = Set(positions)
        var utf16Offset = 0, runStart = -1, runLength = 0
        for (offset, scalar) in text.unicodeScalars.enumerated() {
            let length = scalar.utf16.count
            if wanted.contains(offset) {
                if runStart < 0 { runStart = utf16Offset }
                runLength += length
            } else if runStart >= 0 {
                result.addAttributes(attributes, range: NSRange(location: runStart, length: runLength))
                runStart = -1
                runLength = 0
            }
            utf16Offset += length
        }
        if runStart >= 0 { result.addAttributes(attributes, range: NSRange(location: runStart, length: runLength)) }
    }

    static func highlightedSubtitle(_ text: String, _ positions: [Int]) -> NSAttributedString {
        let font = PaletteLayout.rowFont
        let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Palette.textSecondary]
        guard !positions.isEmpty else { return NSAttributedString(string: text, attributes: base) }
        let result = NSMutableAttributedString(string: text, attributes: base)
        let emphasized: [NSAttributedString.Key: Any] = [
            .font: Typography.system(.default, size: font.pointSize, weight: .semibold), .foregroundColor: Palette.textPrimary,
        ]
        applyHighlightRuns(to: result, text: text, positions: positions, attributes: emphasized)
        return result
    }

    /// Matched characters in full label color and the emphasized weight; the
    /// rest slightly muted, so the match reads without a colored highlight.
    /// theme-scoped: called inside `performWithTheme`.
    /// `face` (a font row's own family) draws every character, the match by color alone.
    static func highlighted(_ text: String, _ positions: [Int], face: NSFont? = nil) -> NSAttributedString {
        let base: [NSAttributedString.Key: Any] = [
            .font: face ?? PaletteLayout.rowFont,
            .foregroundColor: positions.isEmpty ? Palette.textPrimary : Palette.textPrimary.withAlphaComponent(0.78),
        ]
        guard !positions.isEmpty else { return NSAttributedString(string: text, attributes: base) }
        let result = NSMutableAttributedString(string: text, attributes: base)
        let emphasized: [NSAttributedString.Key: Any] = [.font: face ?? PaletteLayout.rowEmphasizedFont, .foregroundColor: Palette.textPrimary]
        applyHighlightRuns(to: result, text: text, positions: positions, attributes: emphasized)
        return result
    }
}
