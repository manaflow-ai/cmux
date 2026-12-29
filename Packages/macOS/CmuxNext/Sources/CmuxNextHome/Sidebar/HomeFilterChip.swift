import AppKit
import CmuxNextDesign

/// The Home list's on filter, as a chip under its search row: "Unread ×" (the user, 2026-11-03,
/// msg 20156: a click on the filter button left the list at No Results with nothing showing that a
/// filter was on). A click turns the filter off. The theme's accent at a low alpha behind the
/// accent text; the header (`HomeSidebarView`) shows it only while the filter is on.
final class HomeFilterChip: ClickableButton {
    /// The chip's sizes at the sidebar's density and text size (``HomeSidebarHeaderMetrics``): its
    /// height, side padding, text size and xmark. The header sets them again on a change.
    var metrics: HomeSidebarHeaderMetrics {
        didSet {
            guard metrics != oldValue else { return }
            applyMetrics()
        }
    }

    private struct TitleCacheKey: Equatable {
        let font: NSFont
        let glyphSize: CGFloat
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init(font: NSFont, glyphSize: CGFloat, color: NSColor) {
            self.font = font
            self.glyphSize = glyphSize
            red = color.redComponent
            green = color.greenComponent
            blue = color.blueComponent
            alpha = color.alphaComponent
        }
    }

    struct AppliedTintState: Equatable {
        let tintColor: CGColor
        let backgroundColor: CGColor
    }

    private struct IntrinsicSizeKey: Equatable {
        let metrics: HomeSidebarHeaderMetrics
        let font: NSFont?
        let title: String
        let attributedTitleLength: Int
    }

    /// The chip's words ("Unread"): the drawn title is them and the xmark.
    let label: String
    private var cachedTitleKey: TitleCacheKey?
    private var cachedIntrinsicKey: IntrinsicSizeKey?
    private(set) var appliedTintState: AppliedTintState?
    private(set) var cachedIntrinsicSize: NSSize?
    var resolveXmarkSymbol: @MainActor (CGFloat, NSColor) -> NSImage? = { pointSize, accent in
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: TypeScale.emphasis)
            .applying(NSImage.SymbolConfiguration(paletteColors: [accent]))
        return NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?.withSymbolConfiguration(config)
    }

    init(title: String, metrics: HomeSidebarHeaderMetrics) {
        self.metrics = metrics
        label = title
        super.init(frame: .zero)
        self.title = title
        setAccessibilityLabel(title)
        isBordered = false
        imagePosition = .noImage
        setAccessibilityIdentifier("cmux.home.sidebar.filterChip")
        setAccessibilityHelp(HomeConversationStrings.filterChipHelp)
        wantsLayer = true
        applyMetrics()
    }

    /// The text at ``metrics``, then the tint (and the xmark) over the new font.
    private func applyMetrics() {
        font = Typography.system(size: metrics.chipFontSize, weight: TypeScale.emphasis)
        cachedIntrinsicKey = nil
        cachedIntrinsicSize = nil
        invalidateIntrinsicContentSize()
        applyTint()
    }

    /// The kern after the text: the text's and the symbol's side bearings make it the 5 pt ink gap
    /// AppKit's trailing image gave (measured at 2x).
    static let xmarkKern: CGFloat = 3

    /// The xmark after the text, in the text: centred on the capitals' height (the user,
    /// 2026-11-23: "align this x"; as AppKit's trailing image it sat 1.25 pt low, on no line of
    /// the text). Tinted in the accent, as the text.
    private func xmark(_ accent: NSColor, font: NSFont) -> (string: NSAttributedString, resolved: Bool) {
        guard let image = resolveXmarkSymbol(metrics.chipGlyphSize, accent) else {
            return (NSAttributedString(), false)
        }
        let attachment = NSTextAttachment()
        attachment.image = image
        let size = image.size
        // The symbol's ink is its alignment rect, not its whole image: that rect's middle on the
        // capitals' middle, on the 2x pixel grid.
        let ink = image.alignmentRect
        let y = font.capHeight / 2 - ink.midY
        attachment.bounds = CGRect(x: 0, y: (y * 2).rounded() / 2, width: size.width, height: size.height)
        return (NSAttributedString(attachment: attachment), true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize {
        let key = IntrinsicSizeKey(metrics: metrics, font: font, title: title, attributedTitleLength: attributedTitle.length)
        if cachedIntrinsicKey == key, let cachedIntrinsicSize { return cachedIntrinsicSize }
        let size = super.intrinsicContentSize
        let computed = NSSize(width: (size.width + 2 * metrics.chipPadding).rounded(.up), height: metrics.chipHeight)
        cachedIntrinsicKey = key
        cachedIntrinsicSize = computed
        return computed
    }

    override var fittingSize: NSSize { intrinsicContentSize }

    override func layout() {
        super.layout()
        let radius = Metrics.buttonCornerRadius(fitting: bounds.size)
        if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
    }

    /// The accent text and fill in the view's theme scope (also on a theme or appearance change).
    func applyTint() {
        let (accent, accentCG, bgCG) = performWithTheme {
            let accent = Palette.litGlyph
            return (accent, accent.cgColor, accent.withAlphaComponent(0.16).cgColor)
        }
        let nextTint = AppliedTintState(tintColor: accentCG, backgroundColor: bgCG)
        if appliedTintState != nextTint || layer?.backgroundColor != bgCG {
            contentTintColor = accent
            if layer?.backgroundColor != bgCG { layer?.backgroundColor = bgCG }
            appliedTintState = nextTint
        }
        let font = font ?? Typography.system(size: metrics.chipFontSize, weight: TypeScale.emphasis)
        var resolvedColor: NSColor?
        effectiveAppearance.performAsCurrentDrawingAppearance { resolvedColor = accent.usingColorSpace(.extendedSRGB) }
        let key = resolvedColor.map { TitleCacheKey(font: font, glyphSize: metrics.chipGlyphSize, color: $0) }
        if let key, cachedTitleKey == key { return }
        let text = NSMutableAttributedString(string: label, attributes: [.foregroundColor: accent, .font: font])
        if text.length > 0 { text.addAttribute(.kern, value: Self.xmarkKern, range: NSRange(location: text.length - 1, length: 1)) }
        let mark = xmark(resolvedColor ?? accent, font: font)
        text.append(mark.string)
        cachedIntrinsicKey = nil
        cachedIntrinsicSize = nil
        attributedTitle = text
        cachedTitleKey = mark.resolved ? key : nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTint()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTint()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        applyTint()
    }
}
