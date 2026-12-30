import AppKit
import CmuxNextDesign

/// `Toggle`: a settings row, its `label` leading and a mini switch trailing (the app's own switch
/// rows). `value` is the state. With `onChange` a flip shows at once and sends `change {value}`, and
/// the next `value` the app sends wins; without it the switch only shows the app's value, disabled.
final class AppSceneToggleNSView: AppSceneNodeNSView {
    struct LabelMetricsKey: Equatable {
        let text: String
        let font: NSFont?
        let scale: CGFloat
    }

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

    private struct PaintKey: Equatable {
        let text: ColorKey
        let scale: CGFloat
    }

    private let label = ChromeLabel(labelWithString: "")
    private let control = DisplayOnlySwitch()
    private(set) var cachedLabelHeight: (key: LabelMetricsKey, height: CGFloat)?
    private var cachedControlSize: NSSize?
    private var appliedPaintKey: PaintKey?
    private var appliedAccessibilityLabel: String?
    var measureLabelSize: @MainActor (ChromeLabel) -> CGSize = { $0.naturalSize }
    var measureControlSize: @MainActor (NSSwitch) -> NSSize = { $0.fittingSize }
    var onPaint: (@MainActor () -> Void)?

    override init(id: String, node: AppSceneNode) {
        super.init(id: id, node: node)
        control.controlSize = .mini
        control.target = self
        control.action = #selector(flipped)
        label.font = Typography.body
        label.maximumNumberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        addSubview(control)
    }

    override func configure(_ node: AppSceneNode) {
        super.configure(node)
        let bodyFont = Typography.body
        if label.font != bodyFont {
            label.font = bodyFont
            cachedLabelHeight = nil
        }
        let nextLabel = node.string("label")
        let nextText = nextLabel ?? ""
        if label.stringValue != nextText {
            label.stringValue = nextText
            cachedLabelHeight = nil
        }
        if appliedAccessibilityLabel != nextLabel {
            appliedAccessibilityLabel = nextLabel
            control.setAccessibilityLabel(nextLabel)
        }
        let nextHidden = nextLabel == nil
        if label.isHidden != nextHidden { label.isHidden = nextHidden }
        let nextState: NSControl.StateValue = node.flag("value") ? .on : .off
        if control.state != nextState { control.state = nextState }
        let nextEnabled = node.flag("onChange") && !node.flag("disabled")
        if control.isEnabled != nextEnabled { control.isEnabled = nextEnabled }
    }

    @objc private func flipped() {
        guard node.flag("onChange") else { return }
        send("change", ["value": .bool(control.state == .on)])
    }

    private func currentLabelHeight() -> CGFloat {
        let key = LabelMetricsKey(text: label.stringValue, font: label.font, scale: window?.backingScaleFactor ?? 2)
        if let cached = cachedLabelHeight, cached.key == key { return cached.height }
        let height = ceil(measureLabelSize(label).height)
        cachedLabelHeight = (key, height)
        return height
    }

    private func resolvedControlSize() -> NSSize {
        if let cached = cachedControlSize { return cached }
        let size = measureControlSize(control)
        cachedControlSize = size
        return size
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override var contentNaturalWidth: CGFloat? {
        label.isHidden ? resolvedControlSize().width : nil
    }

    override func contentHeight(width: CGFloat) -> CGFloat {
        max(resolvedControlSize().height, label.isHidden ? 0 : currentLabelHeight())
    }

    override func layoutContent(in rect: CGRect) {
        let size = resolvedControlSize()
        let nextControlFrame = CGRect(x: rect.maxX - size.width, y: rect.midY - size.height / 2,
                                      width: size.width, height: size.height).integral
        if control.frame != nextControlFrame { control.frame = nextControlFrame }
        guard !label.isHidden else { return }
        let height = currentLabelHeight()
        let nextLabelFrame = CGRect(x: rect.minX, y: rect.midY - height / 2,
                                    width: max(0, nextControlFrame.minX - Metrics.space2 - rect.minX),
                                    height: height).integral
        if label.frame != nextLabelFrame { label.frame = nextLabelFrame }
    }

    override func paint() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let text = Palette.textPrimary
            let key = ColorKey(text).map { PaintKey(text: $0, scale: scale) }
            if let key, appliedPaintKey == key { return }
            label.textColor = text
            appliedPaintKey = key
            onPaint?()
        }
    }
}

/// A switch that a programmatic or accessibility press leaves alone while it is disabled: `NSSwitch.performClick`
/// flips a disabled switch's state, so a display-only toggle would show a value the app never sent.
private final class DisplayOnlySwitch: NSSwitch {
    override func performClick(_ sender: Any?) {
        guard isEnabled else { return }
        super.performClick(sender)
    }
}
