import AppKit

/// One button of a ``GlassMenuStepperRowView``: a standalone rounded pill on the menu surface
/// with a subtle resting fill (brightening on hover and press), inked like the menu's text
/// (tertiary when disabled). A release inside it, or the accessibility press, calls ``onPress``.
@MainActor
final class GlassMenuStepperButton: NSView {
    /// The button's side (points): matches a 28 pt menu row (Helium's Zoom buttons).
    static let side: CGFloat = 28

    var onPress: (() -> Void)?
    var isEnabled = true {
        didSet {
            guard oldValue != isEnabled else { return }
            glyph?.ink = isEnabled ? .primary : .tertiary
            titleLabel?.ink = isEnabled ? .primary : .tertiary
            needsDisplay = true
        }
    }

    private let glyph: ThemedImageView?
    private let titleLabel: ThemedLabel?
    private let showsRestingFill: Bool
    private var isHovering = false { didSet { if oldValue != isHovering { needsDisplay = true } } }
    private var isPressed = false { didSet { if oldValue != isPressed { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

    /// A square pill button showing the SF Symbol `symbol`, labelled `label` for VoiceOver and its
    /// tooltip, with `shortcut`'s keys on the tooltip's keycap.
    init(symbol: String, label: String, shortcut: String? = nil, restingFill: Bool = true) {
        let icon = ThemedImageView()
        glyph = icon
        titleLabel = nil
        showsRestingFill = restingFill
        super.init(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        icon.image = NSImage.menuSymbol(symbol)
        icon.imageScaling = .scaleProportionallyDown
        icon.ink = .primary
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.setAccessibilityElement(false)
        addSubview(icon)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.side), heightAnchor.constraint(equalToConstant: Self.side),
            icon.centerXAnchor.constraint(equalTo: centerXAnchor), icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: MenuMetrics.iconSize),
            icon.heightAnchor.constraint(equalToConstant: MenuMetrics.iconSize),
        ])
        configureAccessibility(label: label, shortcut: shortcut)
    }

    /// A text-only button (the centered zoom percentage between − and +) that stays bare at rest
    /// and highlights on hover so clicking resets to Actual Size.
    init(valueLabel: ThemedLabel, width: CGFloat, label: String, shortcut: String? = nil) {
        glyph = nil
        titleLabel = valueLabel
        showsRestingFill = false
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.side))
        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        valueLabel.setAccessibilityElement(false)
        addSubview(valueLabel)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width), heightAnchor.constraint(equalToConstant: Self.side),
            valueLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            valueLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            valueLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 2),
            valueLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
        ])
        configureAccessibility(label: label, shortcut: shortcut)
    }

    private func configureAccessibility(label: String, shortcut: String?) {
        // The text first: a shortcut set on a view with no tooltip yet is dropped.
        themedToolTip = label
        themedToolTipShortcut = shortcut
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func isAccessibilityEnabled() -> Bool { isEnabled }

    /// The button's rounded corner radius (`Metrics.buttonCornerRadius`: 8 pt continuous squircle).
    var fillCornerRadius: CGFloat { Metrics.buttonCornerRadius }

    struct FillPathKey: Equatable {
        let bounds: NSRect
        let radius: CGFloat
    }

    private(set) var cachedFillPath: (key: FillPathKey, path: NSBezierPath)?

    private func fillPath(radius: CGFloat) -> NSBezierPath {
        let key = FillPathKey(bounds: bounds, radius: radius)
        if let cached = cachedFillPath, cached.key == key { return cached.path }
        let path = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        cachedFillPath = (key, path)
        return path
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = fillCornerRadius
        performWithTheme {
            let color: NSColor? = if isEnabled && isPressed {
                Palette.pressedFill
            } else if isEnabled && isHovering {
                showsRestingFill ? ChromeHover.raisedHoverFill : Palette.hoverFill
            } else if showsRestingFill {
                isEnabled ? Palette.hoverFill : Palette.hoverFill.withAlphaComponent(Palette.hoverFill.alphaComponent * 0.5)
            } else {
                nil
            }
            guard let color else { return }
            color.setFill()
            fillPath(radius: radius).fill()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeAlways])
    }

    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) {
        isHovering = false
        isPressed = false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { return super.mouseDown(with: event) }
        isPressed = isEnabled
    }

    override func mouseUp(with event: NSEvent) {
        guard isPressed else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        isPressed = false
        if inside { press() }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            isPressed = false
            isHovering = false
        }
    }

    override func accessibilityPerformPress() -> Bool { press() }

    /// Runs ``onPress`` when enabled; returns whether it did.
    @discardableResult
    func press() -> Bool {
        guard isEnabled else { return false }
        onPress?()
        return true
    }
}
