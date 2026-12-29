import AppKit
import CmuxNextDesign

/// A count or short label on a capsule of its tone at 14% (secondary by default), in the shortcut
/// face with tabular digits: a Row's trailing `badge` and the `Badge` node.
final class AppSceneBadgeLabel: NSView {
    struct MetricsKey: Equatable {
        let text: String
        let font: NSFont?
        let scale: CGFloat
    }

    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        @MainActor
        init?(_ color: NSColor, in appearance: NSAppearance) {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.extendedSRGB)
            }
            guard let resolved else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct AppliedColorKey: Equatable {
        let color: ColorKey
        let scale: CGFloat
    }

    private let label = ChromeLabel(labelWithString: "")
    private var tone: AppJSON?
    private var configuredText: String?
    private var hasConfigured = false
    private(set) var cachedTextSize: (key: MetricsKey, size: NSSize)?
    private var appliedColorKey: AppliedColorKey?
    var measureNaturalSize: @MainActor (ChromeLabel) -> CGSize = { $0.naturalSize }
    var onApplyColors: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        label.font = Typography.shortcut
        label.maximumNumberOfLines = 1
        // One line, always: a long label truncates rather than wrapping.
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    nonisolated override var isFlipped: Bool { true }

    /// Shows `text` (hidden when nil or empty) in `tone`.
    func configure(text: String?, tone: AppJSON?) {
        let nextText = text ?? ""
        let nextHidden = nextText.isEmpty
        let textChanged = !hasConfigured || configuredText != nextText || label.stringValue != nextText
        let toneChanged = !hasConfigured || self.tone != tone
        let hiddenChanged = isHidden != nextHidden
        guard textChanged || toneChanged || hiddenChanged else { return }
        hasConfigured = true
        configuredText = nextText
        if textChanged {
            label.stringValue = nextText
            cachedTextSize = nil
            needsLayout = true
        }
        if hiddenChanged { isHidden = nextHidden }
        self.tone = tone
        applyColors()
    }

    private func currentTextSize() -> NSSize {
        let key = MetricsKey(text: label.stringValue, font: label.font, scale: window?.backingScaleFactor ?? WindowlessScale.current ?? 2)
        if let cached = cachedTextSize, cached.key == key { return cached.size }
        let size = measureNaturalSize(label)
        cachedTextSize = (key, size)
        return size
    }

    /// Paints the label and capsule in the view's theme.
    func applyColors() {
        performWithTheme {
            let color = tone?.sceneColor ?? Palette.textSecondary
            let scale = window?.backingScaleFactor ?? WindowlessScale.current ?? 2
            let key = ColorKey(color, in: effectiveAppearance).map { AppliedColorKey(color: $0, scale: scale) }
            if let key, appliedColorKey == key { return }
            label.textColor = color
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer?.backgroundColor = color.withAlphaComponent(0.14).cgColor
            }
            appliedColorKey = key
            onApplyColors?()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        cachedTextSize = nil
        needsLayout = true
        applyColors()
    }

    override var fittingSize: NSSize {
        let text = currentTextSize()
        return NSSize(width: ceil(text.width) + 2 * Metrics.space2, height: max(Metrics.iconSize, ceil(text.height)))
    }

    override func layout() {
        super.layout()
        let radius = bounds.height / 2
        if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
        guard !isHidden else { return }
        let text = currentTextSize()
        label.frame = CGRect(x: (bounds.width - text.width) / 2, y: (bounds.height - text.height) / 2,
                             width: ceil(text.width), height: ceil(text.height)).integral
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
        needsDisplay = true
    }
}
