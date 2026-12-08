import CmuxAgentBrands
import AppKit
import CoreText
import CmuxNextDesign

/// Shortcut badges drawn directly (no subviews): one rounded cap per key, printed as a Mac keyboard labels it
/// (`String.keycapLegend`: ⌘ ⌥ ⌃ ⇧, then "return", "tab", "esc", "delete" or the key), on a faint fill
/// with a hairline edge and a legend in the text's own ink (Leo 2026-11-22: "this command palette's icons
/// are really bad and not even properly depicting the keys"; design/palette-keycaps-gallery.html, look C).
/// `keycaps` keeps the keys as the shortcut has them (↩, ⇥: what search and the ranker read); a chord's
/// second stroke (⌘J then S) draws after a plain "then", never as a third cap of one shortcut.
final class PaletteKeycapsView: NSView {
    var keycaps: [String] = [] {
        didSet {
            guard keycaps != oldValue else { return }
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    nonisolated override var isFlipped: Bool { true }

    /// The line the legends center on, in this view's coordinates; nil is the view's middle. A footer button sets it
    /// to its own middle: the view's frame snaps to the window's pixel grid, which on a 1x screen moves the cap half
    /// a point off the label's line when the footer and the cap differ in parity, and the legend drew on that moved
    /// middle (with its own snap, ↩ and ⇥ sat 1 pt above the footer's middle at Default 16 pt; fleet step 60653a70).
    var legendMidY: CGFloat? {
        didSet {
            if legendMidY != oldValue { needsDisplay = true }
        }
    }

    /// The legend's font: the caption's size, emphasized, so a word reads at the size of the text beside it.
    static var font: NSFont { Typography.system(.default, size: Typography.caption.pointSize, weight: TypeScale.emphasis) }

    /// theme-scoped: read inside `performWithTheme` (draw) or for measuring.
    private var attributes: [NSAttributedString.Key: Any] {
        [.font: Self.font, .foregroundColor: Palette.textPrimary.withAlphaComponent(0.82)]
    }

    private var thenAttributes: [NSAttributedString.Key: Any] {
        [.font: Typography.caption, .foregroundColor: Palette.textTertiary]
    }

    /// What draws, left to right: each stroke's caps, a "then" between strokes.
    private enum Piece: Equatable {
        case cap(String)
        case then
    }

    private var pieces: [Piece] {
        keycaps.keycapStrokes.enumerated().flatMap { index, stroke in
            (index == 0 ? [] : [Piece.then]) + stroke.map { Piece.cap($0.keycapLegend) }
        }
    }

    /// A cap's width for `cap`, as given or as its legend (`String.keycapLegend` returns a legend unchanged).
    func capWidth(_ cap: String) -> CGFloat {
        let text = (cap.keycapLegend as NSString).size(withAttributes: attributes).width
        return max(PaletteLayout.keycapSize, ceil(text) + Metrics.space2 * 2)
    }

    private func width(_ piece: Piece) -> CGFloat {
        switch piece {
        case .cap(let legend): capWidth(legend)
        case .then: ceil((PaletteStrings.keycapThen as NSString).size(withAttributes: thenAttributes).width) + Metrics.space1 * 2
        }
    }

    override var intrinsicContentSize: NSSize {
        let pieces = pieces
        guard !pieces.isEmpty else { return .zero }
        return NSSize(width: pieces.map(width).reduce(0, +) + Metrics.space1 * CGFloat(pieces.count - 1), height: PaletteLayout.keycapSize)
    }

    /// Where `text` draws in `rect` (flipped), on the pixel grid. Its ink is centered left to right. Up and
    /// down, a symbol key (⌘ ⌥ ⇧, arrows) or a named key's word ("return", "tab") centers its own ink:
    /// centered by its line box, a glyph drew below the middle of the cap and of the text beside it (#48512).
    /// Single letters, digits and punctuation center the font's capitals instead, so "," "'" "." and "_"
    /// keep their height on the line.
    ///
    /// The ink is the glyphs' outlines, unrounded. `.usesDeviceMetrics` bounds are rounded out to whole pixels
    /// (whole points in a 1x window), which made a word's box up to a pixel taller at one end, and the point
    /// was snapped to the window's scale, not the drawing's: "return" and "tab" sat 1 to 1.25 pt above the
    /// footer's middle at Default 16 pt, Ultra-compact 20 pt and Spacious (fleet step 6e96862e).
    private func baseline(of text: String, in rect: NSRect, attributes: [NSAttributedString.Key: Any]) -> NSPoint {
        let font = (attributes[.font] as? NSFont) ?? Self.font
        // Measured from the baseline, y up.
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let isSymbol = !text.isEmpty && text.unicodeScalars.allSatisfy {
            $0.properties.generalCategory == .otherSymbol || $0.properties.generalCategory == .mathSymbol
        }
        let isWord = text.count > 1 && text.allSatisfy(\.isLetter)
        let y = (isSymbol || isWord) && !ink.isEmpty ? rect.midY + ink.midY : rect.midY + font.capHeight / 2
        let x = ink.isEmpty ? rect.midX - (text as NSString).size(withAttributes: attributes).width / 2 : rect.midX - ink.midX
        return onDevicePixels(NSPoint(x: x, y: y))
    }

    /// `point` on the pixel grid of the context drawing now (the window's backing store, or a bitmap of
    /// another scale such as a 2x snapshot of a 1x window), else of the window.
    private func onDevicePixels(_ point: NSPoint) -> NSPoint {
        guard let context = NSGraphicsContext.current?.cgContext else {
            let scale = window?.backingScaleFactor ?? 2
            return NSPoint(x: (point.x * scale).rounded() / scale, y: (point.y * scale).rounded() / scale)
        }
        let toDevice = context.userSpaceToDeviceSpaceTransform
        let device = point.applying(toDevice)
        return CGPoint(x: device.x.rounded(), y: device.y.rounded()).applying(toDevice.inverted())
    }

    override func draw(_ dirtyRect: NSRect) {
        var x: CGFloat = 0
        let size = PaletteLayout.keycapSize
        let y = (bounds.height - size) / 2
        let hairline = 1 / max(window?.backingScaleFactor ?? 2, 1)
        performWithTheme {
            for piece in pieces {
                let width = width(piece)
                let rect = NSRect(x: x, y: y, width: width, height: size)
                let legendRect = NSRect(x: x, y: (legendMidY ?? bounds.midY) - size / 2, width: width, height: size)
                switch piece {
                case .cap(let legend):
                    let radius = PaletteLayout.keycapCornerRadius
                    Palette.textPrimary.withAlphaComponent(0.07).setFill()
                    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
                    let edge = NSBezierPath(roundedRect: rect.insetBy(dx: hairline / 2, dy: hairline / 2),
                                            xRadius: max(0, radius - hairline / 2), yRadius: max(0, radius - hairline / 2))
                    edge.lineWidth = hairline
                    Palette.textPrimary.withAlphaComponent(0.16).setStroke()
                    edge.stroke()
                    let attributes = attributes
                    (legend as NSString).draw(with: NSRect(origin: baseline(of: legend, in: legendRect, attributes: attributes), size: .zero),
                                              options: [], attributes: attributes)
                case .then:
                    let attributes = thenAttributes
                    let text = PaletteStrings.keycapThen
                    (text as NSString).draw(with: NSRect(origin: baseline(of: text, in: legendRect, attributes: attributes), size: .zero),
                                            options: [], attributes: attributes)
                }
                x += width + Metrics.space1
            }
        }
    }
}

/// Row background: a rounded gray fill for selection and hover, never the
/// system accent. A fill layer under the cell, so a hover eases in and
/// clears at once (`ChromeHover.fade`); selection, reuse and redraws paint
/// at once.
final class PaletteTableRowView: NSTableRowView {
    let fill = CALayer()
    private var fadesNextFill = false

    override func prepareForReuse() {
        super.prepareForReuse()
        dropPendingFade()
    }

    /// A fade asked for before this view showed another row (reused, or updated in place) belongs to its old row.
    func dropPendingFade() {
        fadesNextFill = false
    }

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
        fill.actions = ["bounds": NSNull(), "position": NSNull()]
        fill.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.insertSublayer(fill, at: 0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// A pointer hover change; `animated` fades it.
    func setHovered(_ hovered: Bool, animated: Bool) {
        guard hovered != isHovered else { return }
        fadesNextFill = animated
        isHovered = hovered
    }

    override func layout() {
        super.layout()
        fill.frame = bounds.insetBy(dx: PaletteLayout.listInset, dy: 0)
        // Read again here, so a density change while the palette is open reshapes a reused row.
        fill.cornerRadius = PaletteLayout.rowCornerRadius
    }

    override func drawBackground(in dirtyRect: NSRect) {
        performWithTheme {
            let color = isPaletteSelected ? Palette.selectionFill : isHovered ? Palette.hoverFill : nil
            ChromeHover.paint(fill, color, animated: fadesNextFill && window != nil)
        }
        fadesNextFill = false
    }

    override func drawSelection(in dirtyRect: NSRect) {}
}

/// One reusable result row: icon, highlighted title, subtitle, accessory,
/// keycaps. Laid out by hand; configured, never rebuilt.
final class PaletteRowCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("palette.row")

    private let icon = NSImageView()
    let swatch = PaletteSwatchView()
    private let title = PaletteText.label(Typography.body, tone: nil)
    let subtitle = PaletteText.label(Typography.caption, tone: .secondary)
    private let accessory = PaletteText.label(Typography.caption, tone: .tertiary)
    private let keycaps = PaletteKeycapsView()
    /// An on/off command's state (``PaletteItem/toggleState``), left of the keycaps.
    let toggleBadge = PaletteToggleBadgeView()
    private var symbolName: String?
    private var titleText = ""
    private var titleFace: NSFont?
    private var highlights: [Int] = []
    private var subtitleText = ""
    private var subtitleHighlights: [Int] = []
    private var isSelected = false
    private var swatches: [ThemeRGB] = []
    private var ball: PaletteBall?
    /// Runs the row (the list's click path), set by the list; accessibility's press runs it too.
    var onPress: (() -> Void)?
    private var isPressable = true

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        // A row is one pressable element for accessibility (computer-use probes could not press the Git URL row of
        // Add project: a plain table cell is an unindexed container with no press).
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        icon.imageScaling = .scaleProportionallyDown
        // Its text's right end is the row's right edge, where a key would end.
        accessory.alignment = .right
        subtitle.lineBreakMode = .byTruncatingMiddle
        [icon, swatch, title, subtitle, accessory, toggleBadge, keycaps].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(_ row: PaletteRow, isSelected: Bool) {
        let item = row.item
        let iconKey = item.image.map { "image:\(ObjectIdentifier($0).hashValue)" } ?? item.brand.map { "brand:\($0)" } ?? item.symbol
        if symbolName != iconKey {
            symbolName = iconKey
            // A page's favicon draws as is; an agent row draws its brand mark as a template,
            // tinted like the symbols.
            icon.image = item.image.map { NSImage(cgImage: $0, size: NSSize(width: Metrics.iconSize, height: Metrics.iconSize)) }
                ?? item.brand.flatMap { AgentBrandCatalog.templateImage(brand: $0, size: Metrics.iconSize) }
                ?? PaletteText.symbol(item.symbol ?? "command", size: Metrics.iconSize)
        }
        swatches = item.swatches
        ball = item.ball
        let drawsColor = !item.swatches.isEmpty || item.ball != nil
        swatch.isHidden = !drawsColor
        icon.isHidden = drawsColor
        self.isSelected = isSelected
        titleText = item.title
        titleFace = item.fontFamily.flatMap { PaletteFontFaces.shared.font(family: $0, size: Typography.body.pointSize) }
        highlights = row.highlights
        // A reused cell can come from before a text size change.
        subtitle.refreshFont()
        accessory.refreshFont()
        subtitleText = item.subtitle ?? ""
        subtitleHighlights = item.subtitleHighlights
        // A snippet keeps its start, where its words are; a path keeps both ends.
        subtitle.lineBreakMode = subtitleHighlights.isEmpty ? .byTruncatingMiddle : .byTruncatingTail
        subtitle.isHidden = item.subtitle == nil
        // After the subtitle's text: a snippet draws its words emphasized there.
        applyColors()
        accessory.stringValue = item.accessory ?? ""
        accessory.isHidden = item.accessory == nil
        keycaps.keycaps = item.keycaps ?? []
        keycaps.needsDisplay = true
        keycaps.isHidden = item.keycaps == nil
        let toggleStyle = PaletteTunables.toggleStyle.value
        toggleBadge.style = toggleStyle
        toggleBadge.isOn = item.toggleState ?? false
        toggleBadge.isHidden = item.toggleState == nil || !toggleStyle.drawsBadge
        alphaValue = item.isEnabled ? 1 : 0.45
        setAccessibilityLabel(item.title)
        setAccessibilityEnabled(item.isEnabled)
        isPressable = item.isEnabled
        // VoiceOver reads the state with the title in every style ("Toggle Left Sidebar, On").
        setAccessibilityValue(item.toggleState.map { $0 ? PaletteStrings.on : PaletteStrings.off })
        needsLayout = true
    }

    override func accessibilityPerformPress() -> Bool {
        guard isPressable, let onPress else { return false }
        onPress()
        return true
    }

    func setSelected(_ selected: Bool) {
        isSelected = selected
        performWithTheme { icon.contentTintColor = selected ? Palette.textPrimary : Palette.textSecondary }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        performWithTheme {
            icon.contentTintColor = isSelected ? Palette.textPrimary : Palette.textSecondary
            title.attributedStringValue = Self.highlighted(titleText, highlights, face: titleFace)
            if subtitleHighlights.isEmpty {
                subtitle.stringValue = subtitleText
            } else {
                subtitle.attributedStringValue = Self.highlightedSubtitle(subtitleText, subtitleHighlights)
            }
            swatch.colors = ball.map { [$0.color.ballRGB] } ?? swatches
        }
    }

    override func layout() {
        super.layout()
        let padding = PaletteLayout.listInset + Metrics.space4
        let midY = bounds.midY
        let box = PaletteLayout.iconBox
        icon.frame = NSRect(x: padding, y: midY - box / 2, width: box, height: box)
        swatch.frame = icon.frame.insetBy(dx: 1, dy: 1)
        // Keys and kind labels end on the panel's one right edge, the field's hint's too.
        var right = bounds.maxX - PaletteLayout.trailingInset
        if !keycaps.isHidden {
            let size = keycaps.intrinsicContentSize
            right -= size.width
            keycaps.frame = pixelAligned(NSRect(x: right, y: midY - size.height / 2, width: size.width, height: size.height))
            right -= Metrics.space4
        }
        if !toggleBadge.isHidden {
            let size = toggleBadge.intrinsicContentSize
            right -= size.width
            toggleBadge.frame = pixelAligned(NSRect(x: right, y: midY - size.height / 2, width: size.width, height: size.height))
            right -= Metrics.space4
        }
        if !accessory.isHidden {
            let width = min(PaletteText.fittingWidth(accessory), bounds.width / 4)
            // The cell draws its text inset from the frame; the frame goes past the edge by that inset.
            let inset = PaletteText.textInset(accessory)
            accessory.frame = centered(x: right + inset - width, width: width, field: accessory)
            right -= width - inset + Metrics.space4
        }
        let left = icon.frame.maxX + Metrics.space4
        let available = max(0, right - left)
        let titleWidth = min(PaletteText.fittingWidth(title), available)
        title.frame = centered(x: left, width: titleWidth, field: title)
        if !subtitle.isHidden {
            let x = title.frame.maxX + Metrics.space3
            subtitle.frame = centered(x: x, width: max(0, right - x), field: subtitle)
        }
    }

    private func centered(x: CGFloat, width: CGFloat, field: NSTextField) -> NSRect {
        let height = PaletteText.height(field)
        return pixelAligned(NSRect(x: x, y: (bounds.height - height) / 2, width: width, height: height))
    }

    /// A subtitle snippet with the words it was found by in full label color and a heavier weight,
    /// the rest in the subtitle's own tone. theme-scoped: called inside `performWithTheme`.
    static func highlightedSubtitle(_ text: String, _ positions: [Int]) -> NSAttributedString {
        let font = Typography.caption
        let result = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: Palette.textSecondary])
        let emphasized: [NSAttributedString.Key: Any] = [
            .font: Typography.system(.default, size: font.pointSize, weight: .semibold), .foregroundColor: Palette.textPrimary,
        ]
        let wanted = Set(positions)
        var utf16Offset = 0
        for (offset, scalar) in text.unicodeScalars.enumerated() {
            let length = scalar.utf16.count
            if wanted.contains(offset) {
                result.addAttributes(emphasized, range: NSRange(location: utf16Offset, length: length))
            }
            utf16Offset += length
        }
        return result
    }

    /// Matched characters in full label color and the emphasized weight; the
    /// rest slightly muted, so the match reads without a colored highlight.
    /// theme-scoped: called inside `performWithTheme`.
    /// `face` (a font row's own family) draws every character, the match by color alone.
    static func highlighted(_ text: String, _ positions: [Int], face: NSFont? = nil) -> NSAttributedString {
        let base: [NSAttributedString.Key: Any] = [
            .font: face ?? Typography.body,
            .foregroundColor: positions.isEmpty ? Palette.textPrimary : Palette.textPrimary.withAlphaComponent(0.78),
        ]
        let result = NSMutableAttributedString(string: text, attributes: base)
        guard !positions.isEmpty else { return result }
        let emphasized: [NSAttributedString.Key: Any] = [.font: face ?? Typography.bodyEmphasized, .foregroundColor: Palette.textPrimary]
        let wanted = Set(positions)
        var utf16Offset = 0
        for (offset, scalar) in text.unicodeScalars.enumerated() {
            let length = scalar.utf16.count
            if wanted.contains(offset) {
                result.addAttributes(emphasized, range: NSRange(location: utf16Offset, length: length))
            }
            utf16Offset += length
        }
        return result
    }
}
