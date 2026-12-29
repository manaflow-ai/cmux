import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// One line of what Chief does on Meet Chief's card, as the lab's capability row: a 26 point rounded tile with the
/// glyph, then a short title over one sentence, centred on the tile. Information only: it takes no click.
final class HomeChiefOnboardingFeatureRow: NSView {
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

    private struct AppliedColorKey: Equatable {
        let primary: ColorKey
        let secondary: ColorKey
        let fill: ColorKey
    }

    private struct LayoutKey: Equatable {
        let size: CGSize
        let scale: CGFloat
        let titleHeight: CGFloat
        let detailHeight: CGFloat
    }

    struct TextMetricsKey: Equatable {
        let width: CGFloat
        let scale: CGFloat
        let titleFont: NSFont?
        let detailFont: NSFont?
        let backingScale: CGFloat
    }

    struct TextMetrics: Equatable {
        let titleHeight: CGFloat
        let detailHeight: CGFloat
    }

    let tile = NSView()
    let glyph = NSImageView()
    let title: ChromeLabel
    let detail: ChromeLabel
    let icon: IconName
    private var scale: CGFloat = 1
    private(set) var cachedTextMetrics: (key: TextMetricsKey, metrics: TextMetrics)?
    private var hasAppliedScale = false
    private var renderedGlyphSide: CGFloat?
    private var appliedColorKey: AppliedColorKey?
    private var appliedLayoutKey: LayoutKey?
    var resolveIcon: @MainActor (IconName, CGFloat) -> NSImage = { NSImage.icon($0, size: $1) }
    var measureTitleHeight: @MainActor (ChromeLabel) -> CGFloat = { ceil($0.intrinsicContentSize.height) }
    var measureDetailHeight: @MainActor (ChromeLabel, CGFloat) -> CGFloat = { ceil($0.size(forWidth: $1).height) }
    var onApplyScale: (@MainActor () -> Void)?
    var onApplyColors: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?

    static let tileSide: CGFloat = 26
    static let tileRadius: CGFloat = 7
    static let glyphSide: CGFloat = 14
    static let glyphGap: CGFloat = 10
    static let titleGap: CGFloat = 1
    /// ChromeLabel's own text inset: a label's frame starts this far before its first letter.
    static let labelInset: CGFloat = 2

    init(icon: IconName, title: String, detail: String) {
        self.icon = icon
        self.title = ChromeLabel(labelWithString: title)
        self.detail = ChromeLabel(wrappingLabelWithString: detail)
        super.init(frame: .zero)
        tile.wantsLayer = true
        tile.setAccessibilityElement(false)
        glyph.imageScaling = .scaleProportionallyDown
        glyph.setAccessibilityElement(false)
        tile.addSubview(glyph)
        self.title.isSelectable = false
        self.title.lineBreakMode = .byTruncatingTail
        self.detail.isSelectable = false
        self.detail.maximumNumberOfLines = 0
        for view in [tile, self.title, self.detail] as [NSView] { addSubview(view) }
        // VoiceOver reads the row as one line: its title, then its sentence.
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("\(title). \(detail)")
        applyScale(1)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    func applyScale(_ scale: CGFloat) {
        if hasAppliedScale, self.scale == scale, glyph.image != nil { return }
        hasAppliedScale = true
        self.scale = scale
        let glyphSide = Self.glyphSide * scale
        if renderedGlyphSide != glyphSide || glyph.image == nil {
            glyph.image = resolveIcon(icon, glyphSide)
            renderedGlyphSide = glyphSide
        }
        let radius = Self.tileRadius * scale
        if tile.layer?.cornerRadius != radius { tile.layer?.cornerRadius = radius }
        title.font = .systemFont(ofSize: TypeScale.Base.body * scale, weight: TypeScale.emphasis)
        detail.font = .systemFont(ofSize: TypeScale.Base.detail * scale)
        cachedTextMetrics = nil
        appliedLayoutKey = nil
        onApplyScale?()
        needsLayout = true
    }

    func applyColors(primary: NSColor, secondary: NSColor, tile fill: NSColor) { // theme-scoped
        let key: AppliedColorKey?
        if let primaryKey = ColorKey(primary),
           let secondaryKey = ColorKey(secondary),
           let fillKey = ColorKey(fill) {
            key = AppliedColorKey(primary: primaryKey, secondary: secondaryKey, fill: fillKey)
        } else {
            key = nil
        }
        if let key, appliedColorKey == key { return }
        title.textColor = primary
        detail.textColor = secondary
        glyph.contentTintColor = primary
        tile.layer?.backgroundColor = fill.cgColor
        appliedColorKey = key
        onApplyColors?()
    }

    private var textX: CGFloat { (Self.tileSide + Self.glyphGap - Self.labelInset) * scale }

    private func currentTextMetrics(for inner: CGFloat) -> TextMetrics {
        let key = TextMetricsKey(width: inner, scale: scale, titleFont: title.font, detailFont: detail.font,
                                 backingScale: window?.backingScaleFactor ?? 2)
        if let cached = cachedTextMetrics, cached.key == key { return cached.metrics }
        let metrics = TextMetrics(titleHeight: measureTitleHeight(title),
                                  detailHeight: measureDetailHeight(detail, inner))
        cachedTextMetrics = (key, metrics)
        return metrics
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    private func textHeight(_ inner: CGFloat) -> CGFloat {
        let metrics = currentTextMetrics(for: inner)
        return metrics.titleHeight + Self.titleGap * scale + metrics.detailHeight
    }

    /// The row's height in a column `width` wide.
    func height(for width: CGFloat) -> CGFloat {
        max(Self.tileSide * scale, textHeight(max(0, width - textX + Self.labelInset * scale)))
    }

    override func layout() {
        super.layout()
        let inner = max(0, bounds.width - textX + Self.labelInset * scale)
        let metrics = currentTextMetrics(for: inner)
        let key = LayoutKey(size: bounds.size, scale: scale, titleHeight: metrics.titleHeight, detailHeight: metrics.detailHeight)
        if appliedLayoutKey == key { return }
        let side = Self.tileSide * scale
        let text = metrics.titleHeight + Self.titleGap * scale + metrics.detailHeight
        let tileFrame = CGRect(x: 0, y: ((bounds.height - side) / 2).rounded(), width: side, height: side)
        if tile.frame != tileFrame { tile.frame = tileFrame }
        let glyphSide = Self.glyphSide * scale
        let glyphFrame = CGRect(x: (side - glyphSide) / 2, y: (side - glyphSide) / 2, width: glyphSide, height: glyphSide)
        if glyph.frame != glyphFrame { glyph.frame = glyphFrame }
        var y = ((bounds.height - text) / 2).rounded()
        let titleFrame = CGRect(x: textX, y: y, width: inner, height: metrics.titleHeight)
        if title.frame != titleFrame { title.frame = titleFrame }
        y += metrics.titleHeight + Self.titleGap * scale
        let detailFrame = CGRect(x: textX, y: y, width: inner, height: metrics.detailHeight)
        if detail.frame != detailFrame { detail.frame = detailFrame }
        appliedLayoutKey = key
        onLayoutPass?()
    }
}
