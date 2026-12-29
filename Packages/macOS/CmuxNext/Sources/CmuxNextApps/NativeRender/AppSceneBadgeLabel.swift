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

    private let label = ChromeLabel(labelWithString: "")
    private var tone: AppJSON?
    private(set) var cachedTextSize: (key: MetricsKey, size: NSSize)?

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
        let textChanged = label.stringValue != nextText
        let toneChanged = self.tone != tone
        guard textChanged || toneChanged || isHidden != nextHidden else { return }
        if textChanged { label.stringValue = nextText }
        isHidden = nextHidden
        self.tone = tone
        if textChanged { needsLayout = true }
        applyColors()
    }

    /// Paints the label and capsule in the view's theme.
    func applyColors() {
        performWithTheme {
            let color = tone?.sceneColor ?? Palette.textSecondary
            label.textColor = color
            layer?.backgroundColor = color.withAlphaComponent(0.14).cgColor
        }
    }

    private func currentTextSize() -> NSSize {
        let key = MetricsKey(text: label.stringValue, font: label.font, scale: window?.backingScaleFactor ?? WindowlessScale.current ?? 2)
        if let cached = cachedTextSize, cached.key == key { return cached.size }
        let size = label.naturalSize
        cachedTextSize = (key, size)
        return size
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        cachedTextSize = nil
        needsLayout = true
    }

    override var fittingSize: NSSize {
        let text = currentTextSize()
        return NSSize(width: ceil(text.width) + 2 * Metrics.space2, height: max(Metrics.iconSize, ceil(text.height)))
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        guard !isHidden else { return }
        let text = currentTextSize()
        label.frame = CGRect(x: (bounds.width - text.width) / 2, y: (bounds.height - text.height) / 2,
                             width: ceil(text.width), height: ceil(text.height)).integral
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }
}
