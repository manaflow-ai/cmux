import AppKit
import CmuxNextDesign

/// One row of the Create a Space page: a rounded field in the hover fill, lit under the pointer when it acts on a
/// click (`onPress`). The name row holds a text field and does not light.
final class SpaceComposerRow: NSView {
    var onPress: ((SpaceComposerRow) -> Void)?
    /// No fill at rest (the name row's icon slot, inside the row's own fill).
    var restsClear = false { didSet { if restsClear != oldValue { needsDisplay = true } } }
    private var isHovered = false { didSet { if isHovered != oldValue { needsDisplay = true } } }
    private var isPressed = false { didSet { if isPressed != oldValue { needsDisplay = true } } }
    private var trackingArea: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
    }

    /// The page's rows and buttons round more than the sidebar's rows (Lucas 2026-12-07: "more roundness"): 10 pt on
    /// the 34 pt row, the same share of any height.
    static func cornerRadius(height: CGFloat) -> CGFloat { (height * 0.3).rounded() }

    override func setFrameSize(_ newSize: NSSize) {
        let oldRadius = Self.cornerRadius(height: bounds.height)
        super.setFrameSize(newSize)
        if Self.cornerRadius(height: bounds.height) != oldRadius { needsDisplay = true }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateLayer() {
        performWithTheme {
            let radius = Self.cornerRadius(height: bounds.height)
            if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
            let lit = onPress != nil && (isHovered || isPressed)
            let bg = (isPressed && onPress != nil ? Palette.pressedFill : lit ? Palette.selectionFill : restsClear ? .clear : Palette.hoverFill).cgColor
            if layer?.backgroundColor != bg { layer?.backgroundColor = bg }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&trackingArea, options: [.mouseEnteredAndExited, .activeAlways])
    }

    override func mouseEntered(with event: NSEvent) {
        guard onPress != nil else { return }
        isHovered = true
    }
    override func mouseExited(with event: NSEvent) {
        if isHovered { isHovered = false }
        if isPressed { isPressed = false }
    }
    override func mouseDown(with event: NSEvent) {
        guard onPress != nil else { return super.mouseDown(with: event) }
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        guard isPressed else { return }
        isPressed = false
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onPress?(self)
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?(self)
        return onPress != nil
    }
}

/// The page's Create Space (the accent-filled primary) and Cancel (quiet text) buttons. Drawn as a layer, so a
/// window that is not key does not gray it as a bezel button would.
final class SpaceComposerButton: NSView {
    enum Style { case primary, quiet }

    let style: Style
    var onPress: (() -> Void)?
    var isEnabled = true {
        didSet {
            guard isEnabled != oldValue else { return }
            alphaValue = isEnabled ? 1 : 0.45
            setAccessibilityEnabled(isEnabled)
        }
    }
    let label = ChromeLabel(labelWithString: "")
    private struct LabelMetricsKey: Equatable {
        let fontSize: CGFloat
        let weight: NSFont.Weight
    }
    private var lastLabelMetricsKey: LabelMetricsKey?
    private var cachedLabelHeight: CGFloat = 0
    private var lastLabelBounds: CGRect?
    private var isHovered = false { didSet { if isHovered != oldValue { needsDisplay = true } } }
    private var isPressed = false { didSet { if isPressed != oldValue { needsDisplay = true } } }
    private var trackingArea: NSTrackingArea?

    init(style: Style, title: String) {
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        label.stringValue = title
        label.alignment = .center
        label.setAccessibilityElement(false)
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        let weight: NSFont.Weight = style == .primary ? TypeScale.emphasis : .regular
        let metricsKey = LabelMetricsKey(fontSize: TypeScale.body, weight: weight)
        if lastLabelMetricsKey != metricsKey {
            label.font = .systemFont(ofSize: TypeScale.body, weight: weight)
            cachedLabelHeight = ceil(label.intrinsicContentSize.height)
            lastLabelMetricsKey = metricsKey
            lastLabelBounds = nil
        }
        guard lastLabelBounds != bounds else { return }
        label.frame = NSRect(x: 0, y: ((bounds.height - cachedLabelHeight) / 2).rounded(), width: bounds.width, height: cachedLabelHeight)
        lastLabelBounds = bounds
    }

    override func updateLayer() {
        performWithTheme {
            layer?.cornerRadius = SpaceComposerRow.cornerRadius(height: bounds.height)
            switch style {
            case .primary:
                let fill = Palette.accentFill
                layer?.backgroundColor = (isPressed && isEnabled ? fill.blended(withFraction: 0.15, of: .black) ?? fill
                    : isHovered && isEnabled ? fill.blended(withFraction: 0.08, of: .white) ?? fill : fill).cgColor
                label.textColor = Palette.onAccent
            case .quiet:
                layer?.backgroundColor = (isPressed ? Palette.pressedFill : isHovered ? Palette.hoverFill : .clear).cgColor
                label.textColor = isHovered || isPressed ? Palette.textPrimary : Palette.textSecondary
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&trackingArea, options: [.mouseEnteredAndExited, .activeAlways])
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false; isPressed = false }
    override func mouseDown(with event: NSEvent) { if isEnabled { isPressed = true } }
    override func mouseUp(with event: NSEvent) {
        guard isPressed else { return }
        isPressed = false
        guard isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onPress?()
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onPress?()
        return true
    }
}

/// The page's picture: three cards fanned like a hand, the middle one in the space's color, so the choice of
/// color shows at once. Drawn with layers.
final class SpaceComposerArt: NSView {
    var color: GroupColor? { didSet { if color != oldValue { needsDisplay = true } } }
    private let cards = (0..<3).map { _ in CALayer() }
    let glyph = CAShapeLayer()
    static let size = CGSize(width: 76, height: 50)
    private static let card = CGSize(width: 30, height: 40)
    private static let plusPath: CGPath = {
        let plus = CGMutablePath(), c = CGPoint(x: card.width / 2, y: card.height / 2), arm: CGFloat = 5
        plus.move(to: CGPoint(x: c.x - arm, y: c.y)); plus.addLine(to: CGPoint(x: c.x + arm, y: c.y))
        plus.move(to: CGPoint(x: c.x, y: c.y - arm)); plus.addLine(to: CGPoint(x: c.x, y: c.y + arm))
        return plus
    }()
    private var lastLayoutBounds: CGRect?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for card in cards {
            card.cornerCurve = .continuous
            card.cornerRadius = 6
            card.borderWidth = 1
            layer?.addSublayer(card)
        }
        glyph.fillColor = nil
        glyph.lineWidth = 1.5
        glyph.lineCap = .round
        cards[1].addSublayer(glyph)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }

    override func layout() {
        super.layout()
        guard lastLayoutBounds != bounds || glyph.path == nil else { return }
        let size = Self.card, mid = CGPoint(x: bounds.midX, y: bounds.midY + 3)
        // The outer cards lean out from the middle one's foot, as a hand of cards fans.
        let fan: [(dx: CGFloat, angle: CGFloat)] = [(-17, -0.26), (0, 0), (17, 0.26)]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (card, spec) in zip(cards, fan) {
            card.bounds = CGRect(origin: .zero, size: size)
            card.position = CGPoint(x: mid.x + spec.dx, y: mid.y)
            card.setAffineTransform(CGAffineTransform(rotationAngle: spec.angle))
        }
        cards[1].zPosition = 1
        glyph.frame = cards[1].bounds
        if glyph.path !== Self.plusPath { glyph.path = Self.plusPath }
        CATransaction.commit()
        lastLayoutBounds = bounds
    }

    override func updateLayer() {
        performWithTheme {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let outer = Palette.selectionFill.cgColor, stroke = Palette.separator.cgColor
            for card in [cards[0], cards[2]] {
                card.backgroundColor = outer
                card.borderColor = stroke
            }
            let tint = color?.markColor ?? Palette.textTertiary
            cards[1].backgroundColor = tint.cgColor
            cards[1].borderColor = stroke
            glyph.strokeColor = (color == nil ? Palette.sidebarBackground.withAlphaComponent(1) : NSColor.white).cgColor
            CATransaction.commit()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
