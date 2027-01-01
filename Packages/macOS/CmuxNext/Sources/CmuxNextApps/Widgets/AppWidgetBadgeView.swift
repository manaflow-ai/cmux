import AppKit
import CmuxNextDesign

/// Edit mode's minus badge on a widget tile (Apple's remove badge): a small round button. Held, it
/// changes only its fill (design/pressed-state.md); the glyph stays.
final class AppWidgetBadgeView: NSView {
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

    private struct AppliedLayerKey: Equatable {
        let isPressed: Bool
        let fill: ColorKey
        let border: ColorKey
        let bar: ColorKey
        let borderWidth: CGFloat
        let scale: CGFloat
    }

    /// The badge's side.
    static let side: CGFloat = 18
    var onPress: (() -> Void)?
    private static let noActions: [String: any CAAction] = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
    private let disc = CALayer()
    private let bar = CALayer()
    private var lastLaidOutBounds: CGRect?
    private var appliedLayerKey: AppliedLayerKey?
    var onLayoutLayers: (@MainActor () -> Void)?
    var onUpdateLayer: (@MainActor () -> Void)?
    var isPressed = false {
        didSet { if isPressed != oldValue { needsDisplay = true } }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        for sublayer in [disc, bar] {
            sublayer.actions = Self.noActions
            layer?.addSublayer(sublayer)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(AppWidgetStrings.remove)
        themedToolTip = AppWidgetStrings.remove
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }

    override func layout() {
        super.layout()
        guard lastLaidOutBounds != bounds else { return }
        lastLaidOutBounds = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        disc.frame = bounds
        disc.cornerRadius = bounds.height / 2
        let width = floor(bounds.width * 0.5), height: CGFloat = 2
        bar.frame = CGRect(x: (bounds.width - width) / 2, y: (bounds.height - height) / 2, width: width, height: height)
        bar.cornerRadius = height / 2
        CATransaction.commit()
        onLayoutLayers?()
    }

    override func updateLayer() {
        let pressed = isPressed
        let borderWidth = Metrics.dividerThickness
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let fill = pressed ? Palette.pressedFill : Palette.badgeFill
            let border = Palette.separator
            let barColor = Palette.textPrimary
            let key: AppliedLayerKey?
            if let fillKey = ColorKey(fill),
               let borderKey = ColorKey(border),
               let barKey = ColorKey(barColor) {
                key = AppliedLayerKey(
                    isPressed: pressed,
                    fill: fillKey,
                    border: borderKey,
                    bar: barKey,
                    borderWidth: borderWidth,
                    scale: scale
                )
            } else {
                key = nil
            }
            if let key, appliedLayerKey == key { return }
            disc.backgroundColor = fill.cgColor
            disc.borderColor = border.cgColor
            disc.borderWidth = borderWidth
            bar.backgroundColor = barColor.cgColor
            appliedLayerKey = key
            onUpdateLayer?()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsDisplay = true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) { isPressed = true }

    override func mouseDragged(with event: NSEvent) {
        isPressed = bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        let fire = isPressed
        isPressed = false
        if fire { onPress?() }
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }
}
