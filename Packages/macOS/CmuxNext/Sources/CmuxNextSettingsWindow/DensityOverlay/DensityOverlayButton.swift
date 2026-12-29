import AppKit
import CmuxNextDesign

/// The Density Overlay Playground's small gray button (Capture, Controls…, the offset nudges): the AppKit twin of
/// Settings' `SettingsButtonStyle`, the theme's hover fill at rest and its selection fill while pressed, the title in
/// the body font and primary ink. The view sets ``tokens`` from `SettingsTheme` on every theme change.
final class DensityOverlayButton: ClickableButton {
    /// The title.
    private let label: String
    /// The colors it draws in (the Settings window's theme).
    var tokens: ThemeTokens { didSet { if tokens != oldValue { refresh() } } }

    init(title: String, tokens: ThemeTokens = ThemeScope.app.tokens, target: AnyObject?, action: Selector) {
        self.tokens = tokens
        label = title
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .none
        wantsLayer = true
        self.target = target
        self.action = action
        setContentHuggingPriority(.required, for: .horizontal)
        setAccessibilityLabel(title)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private static let centeredStyle: NSParagraphStyle = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        return paragraph
    }()
    private var cachedLabelSize: (font: NSFont, size: NSSize)?
    private(set) var cachedTitleKey: (font: NSFont, color: NSColor)?
    private var cachedLayoutMetrics: (font: NSFont, space4: CGFloat, space2: CGFloat)?

    override var title: String { didSet { cachedTitleKey = nil } }
    override var isHighlighted: Bool { didSet { if isHighlighted != oldValue { applyFill() } } }

    override var intrinsicContentSize: NSSize {
        let font = Typography.body
        let size: NSSize
        if let cached = cachedLabelSize, cached.font == font {
            size = cached.size
        } else {
            size = (label as NSString).size(withAttributes: [.font: font])
            cachedLabelSize = (font, size)
        }
        return NSSize(width: ceil(size.width) + 2 * Metrics.space4, height: ceil(size.height) + 2 * Metrics.space2)
    }

    /// Applies the fill, corner and title for the current tokens, metrics and press state.
    func refresh() {
        layer?.cornerRadius = Metrics.buttonCornerRadius
        applyFill()
        let font = Typography.body
        let color = tokens.textPrimary.nsColor
        if cachedTitleKey?.font != font || cachedTitleKey?.color != color {
            cachedTitleKey = (font, color)
            attributedTitle = NSAttributedString(string: label, attributes: [
                .font: font, .foregroundColor: color, .paragraphStyle: Self.centeredStyle,
            ])
        }
        let space4 = Metrics.space4, space2 = Metrics.space2
        if cachedLayoutMetrics?.font != font || cachedLayoutMetrics?.space4 != space4 || cachedLayoutMetrics?.space2 != space2 {
            cachedLayoutMetrics = (font, space4, space2)
            invalidateIntrinsicContentSize()
        }
    }

    private func applyFill() {
        layer?.backgroundColor = (isHighlighted ? tokens.selectionFill : tokens.hoverFill).nsColor.cgColor
    }
}
