import AppKit
import CmuxNextDesign

/// Edit mode's minus badge on a widget tile (Apple's remove badge): a small round button. Held, it
/// changes only its fill (design/pressed-state.md); the glyph stays.
final class AppWidgetBadgeView: NSView {
    /// The badge's side.
    static let side: CGFloat = 18
    var onPress: (() -> Void)?
    struct PaintState: Equatable {
        let discBackgroundColor: CGColor
        let discBorderColor: CGColor
        let discBorderWidth: CGFloat
        let barBackgroundColor: CGColor
    }

    private let disc = CALayer()
    private let bar = CALayer()
    private(set) var lastLayoutBounds: NSRect?
    private(set) var appliedPaintState: PaintState?
    private var isPressed = false {
        didSet { if isPressed != oldValue { needsDisplay = true } }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        for sublayer in [disc, bar] {
            sublayer.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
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
        if lastLayoutBounds == bounds, disc.frame == bounds { return }
        lastLayoutBounds = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if disc.frame != bounds { disc.frame = bounds }
        let discRadius = bounds.height / 2
        if disc.cornerRadius != discRadius { disc.cornerRadius = discRadius }
        let width = floor(bounds.width * 0.5), height: CGFloat = 2
        let barFrame = CGRect(x: (bounds.width - width) / 2, y: (bounds.height - height) / 2, width: width, height: height)
        if bar.frame != barFrame { bar.frame = barFrame }
        let barRadius = height / 2
        if bar.cornerRadius != barRadius { bar.cornerRadius = barRadius }
        CATransaction.commit()
    }

    override func updateLayer() {
        let borderWidth = Metrics.dividerThickness
        performWithTheme {
            let discBg = (isPressed ? Palette.pressedFill : Palette.badgeFill).cgColor
            let discBorder = Palette.separator.cgColor
            let barBg = Palette.textPrimary.cgColor
            let nextState = PaintState(
                discBackgroundColor: discBg,
                discBorderColor: discBorder,
                discBorderWidth: borderWidth,
                barBackgroundColor: barBg
            )
            if appliedPaintState == nextState,
               disc.backgroundColor == discBg,
               disc.borderColor == discBorder,
               disc.borderWidth == borderWidth,
               bar.backgroundColor == barBg {
                return
            }
            if disc.backgroundColor != discBg { disc.backgroundColor = discBg }
            if disc.borderColor != discBorder { disc.borderColor = discBorder }
            if disc.borderWidth != borderWidth { disc.borderWidth = borderWidth }
            if bar.backgroundColor != barBg { bar.backgroundColor = barBg }
            appliedPaintState = nextState
        }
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
