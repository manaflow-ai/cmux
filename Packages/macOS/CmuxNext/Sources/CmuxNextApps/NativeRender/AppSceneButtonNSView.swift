import AppKit
import CmuxNextDesign

/// `Button`: its `title` (primary, or danger when `destructive`), or its children laid out in a row
/// as the label. A click sends `tap`; hover and press paint the shared chrome fill.
final class AppSceneButtonNSView: AppSceneNodeNSView {
    struct TitleMetricsKey: Equatable {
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

    private struct InkKey: Equatable {
        let color: ColorKey
        let scale: CGFloat
    }

    private let title = ChromeLabel(labelWithString: "")
    private let fill = CALayer()
    private var pointerHover: PointerHover?
    private var isHovered = false
    private var isPressed = false
    private var configuredAccessibilityLabel: String?
    private var hasConfiguredAccessibility = false
    private(set) var cachedTitleSize: (key: TitleMetricsKey, size: NSSize)?
    private var appliedInkKey: InkKey?
    var measureTitleSize: @MainActor (ChromeLabel) -> CGSize = { $0.naturalSize }
    var onApplyInk: (@MainActor () -> Void)?

    private static let fillActions: [String: any CAAction] = [
        "backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull(),
    ]

    override init(id: String, node: AppSceneNode) {
        super.init(id: id, node: node)
        fill.actions = Self.fillActions
        fill.cornerCurve = .continuous
        layer?.addSublayer(fill)
        title.maximumNumberOfLines = 1
        title.lineBreakMode = .byTruncatingTail
        addSubview(title)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        pointerHover = PointerHover(self) { [weak self] hovering in
            guard let self, self.isHovered != hovering else { return }
            self.isHovered = hovering
            self.needsDisplay = true
        }
    }

    override var isTappable: Bool { !node.flag("disabled") }

    override func configure(_ node: AppSceneNode) {
        super.configure(node)
        let rawTitle = node.string("title")
        let nextTitle = rawTitle ?? ""
        if title.stringValue != nextTitle {
            title.stringValue = nextTitle
            cachedTitleSize = nil
        }
        let nextFont = Typography.body
        if title.font != nextFont {
            title.font = nextFont
            cachedTitleSize = nil
        }
        let nextHidden = rawTitle == nil
        if title.isHidden != nextHidden { title.isHidden = nextHidden }
        let nextAccessibility = rawTitle ?? node.string("help")
        if !hasConfiguredAccessibility || configuredAccessibilityLabel != nextAccessibility {
            hasConfiguredAccessibility = true
            configuredAccessibilityLabel = nextAccessibility
            setAccessibilityLabel(nextAccessibility)
        }
    }

    private func currentTitleSize() -> NSSize {
        let key = TitleMetricsKey(text: title.stringValue, font: title.font, scale: window?.backingScaleFactor ?? WindowlessScale.current ?? 2)
        if let cached = cachedTitleSize, cached.key == key { return cached.size }
        let size = measureTitleSize(title)
        cachedTitleSize = (key, size)
        return size
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        cachedTitleSize = nil
        needsLayout = true
    }

    /// Children label the button only when it has no title.
    private var labelChildren: [AppSceneNodeNSView] { title.isHidden ? childViews : [] }

    override var contentNaturalWidth: CGFloat? {
        if !title.isHidden { return ceil(currentTitleSize().width) + 2 * Metrics.space2 }
        var total: CGFloat = 0
        for child in labelChildren {
            guard let width = child.naturalWidth else { return nil }
            total += width
        }
        return total + Metrics.space2 * CGFloat(max(0, labelChildren.count - 1)) + 2 * Metrics.space2
    }

    override func contentHeight(width: CGFloat) -> CGFloat {
        let label = title.isHidden ? (labelChildren.map { $0.height(width: width) }.max() ?? 0) : ceil(currentTitleSize().height)
        return max(label + 2 * Metrics.space1, Metrics.iconSize + Metrics.space2)
    }

    override func layoutContent(in rect: CGRect) {
        if fill.frame != rect { fill.frame = rect }
        if fill.cornerRadius != Metrics.buttonCornerRadius { fill.cornerRadius = Metrics.buttonCornerRadius }
        let inner = rect.insetBy(dx: Metrics.space2, dy: 0)
        if !title.isHidden {
            let height = ceil(currentTitleSize().height)
            title.frame = CGRect(x: inner.minX, y: rect.midY - height / 2, width: inner.width, height: height).integral
            return
        }
        var x = inner.minX
        for child in labelChildren {
            let width = child.naturalWidth ?? inner.width
            let height = child.height(width: width)
            child.frame = CGRect(x: x, y: rect.midY - height / 2, width: width, height: height).integral
            x += width + Metrics.space2
        }
    }

    override func paint() {
        performWithTheme {
            let color = node.flag("destructive") ? Palette.danger : Palette.textPrimary
            let scale = window?.backingScaleFactor ?? WindowlessScale.current ?? 2
            let key = ColorKey(color, in: effectiveAppearance).map { InkKey(color: $0, scale: scale) }
            if key == nil || appliedInkKey != key {
                title.textColor = color
                appliedInkKey = key
                onApplyInk?()
            }
            let state = ChromeHover.State(hovering: isHovered && isTappable, pressed: isPressed)
            ChromeHover.paint(fill, ChromeHover.fillColor(state), animated: window != nil, pressed: isPressed)
        }
    }

    override func pressChanged(_ pressed: Bool) {
        guard isPressed != pressed else { return }
        isPressed = pressed
        needsDisplay = true
    }
}
