import AppKit
import CmuxNextDesign

/// A button of Meet Chief's card, in the lab's pill shapes (outputs/2026-12-07-chief-onboarding, inline): the
/// filled primary (Continue, Start chatting) and the hairlined secondary (Back), 29 points high; the quiet text
/// button (Skip), 28; a small link (Open Settings); or one segment of a picker (a density, the text size's minus and
/// plus), 23 points in its track, raised while it is the one picked. Drawn as a layer, not a bezel NSButton, which
/// turns gray when the window is not key and reads as disabled. It lights under the pointer, darkens while pressed,
/// and runs `onClick` on a click released inside it, on VoiceOver's press, and on Return while it has keyboard focus
/// (Home sends Space, like every printable key, to the message box first).
final class HomeChiefOnboardingButton: NSView {
    enum Style { case primary, secondary, quiet, link, segment }

    /// A style's colours at rest, under the pointer and pressed (caller resolves them inside `performWithTheme`).
    struct Ink {
        var text: NSColor
        var hoverText: NSColor
        var fill: NSColor = .clear
        var hoverFill: NSColor = .clear
        var pressedFill: NSColor = .clear
        var border: NSColor = .clear
    }

    let style: Style
    let label = ChromeLabel(labelWithString: "")
    var onClick: () -> Void = {}
    /// A segment that is the one picked: raised in its track with a hairline and a small shadow.
    var isOn = false { didSet { if isOn != oldValue { applyFont(); paint(); setAccessibilityValue(isOn) } } }
    /// Off: dimmed, and clicks do nothing (the text size at the end of its range).
    var isEnabled = true { didSet { if isEnabled != oldValue { alphaValue = isEnabled ? 1 : 0.4; setAccessibilityEnabled(isEnabled) } } }
    var title: String {
        get { label.stringValue }
        set {
            guard label.stringValue != newValue else { return }
            label.stringValue = newValue
            setAccessibilityLabel(newValue)
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    private var scale: CGFloat = 1
    private var ink = Ink(text: .labelColor, hoverText: .labelColor)
    /// A segment's raised fill and its text when picked, and its text when not.
    private var onFill = NSColor.clear
    private var onText = NSColor.labelColor
    private var isHovered = false { didSet { if isHovered != oldValue { paint() } } }
    private var isPressed = false { didSet { if isPressed != oldValue { paint() } } }

    init(style: Style, title: String) {
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        focusRingType = .none
        label.isSelectable = false
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.setAccessibilityElement(false)
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        self.title = title
        applyScale(1)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// The style's height at scale 1 (the lab's `.btn-imsg-*`, `.cmux-seg`).
    static func height(_ style: Style) -> CGFloat {
        switch style {
        case .primary, .secondary: 29
        case .quiet: 28
        case .segment: 23
        case .link: 20
        }
    }

    /// The room either side of the title.
    private var padding: CGFloat {
        switch style {
        case .primary: 14
        case .secondary: 12
        case .segment: 9
        case .quiet: 8
        case .link: 6
        }
    }

    var height: CGFloat { Self.height(style) * scale }

    /// The button's width: its title with room either side.
    var fittingWidth: CGFloat { ceil(label.attributedStringValue.size().width) + 2 * padding * scale }

    /// One device pixel.
    private var hairline: CGFloat { 1 / max(1, window?.backingScaleFactor ?? 2) }

    func applyScale(_ scale: CGFloat) {
        self.scale = scale
        applyFont()
        switch style {
        case .primary, .secondary, .quiet: layer?.cornerRadius = height / 2 // radius-allow: the Meet Chief lab's capsule buttons
        // Concentric with its 8 point track, 2 points in.
        case .segment, .link: layer?.cornerRadius = 6 * scale // radius-allow: a concentric child of its 8 pt segment track
        }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private func applyFont() {
        let size = (style == .primary ? TypeScale.Base.body : TypeScale.Base.detail) * scale
        let emphasis = style == .primary || (style == .segment && isOn)
        label.font = .systemFont(ofSize: size, weight: emphasis ? TypeScale.emphasis : TypeScale.regular)
    }

    /// The colours of a primary, secondary, quiet or link button, or of a segment while not picked.
    func applyInk(_ ink: Ink) { // theme-scoped
        self.ink = ink
        paint()
    }

    /// A segment's colours when picked: the raised fill and its text.
    func applySegmentOn(fill: NSColor, text: NSColor) { // theme-scoped
        onFill = fill
        onText = text
        paint()
    }

    private func paint() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let live = isEnabled
        if style == .segment, isOn {
            label.textColor = onText
            layer?.backgroundColor = onFill.cgColor
            layer?.borderWidth = hairline
            layer?.borderColor = ink.border.cgColor
            layer?.shadowOpacity = 1
            layer?.shadowColor = NSColor.black.withAlphaComponent(0.16).cgColor
            layer?.shadowOffset = CGSize(width: 0, height: -1)
            layer?.shadowRadius = 1
            return
        }
        layer?.shadowOpacity = 0
        label.textColor = isHovered && live ? ink.hoverText : ink.text
        // Keyboard focus is the hover fill: a quiet concentric highlight, never the system's blue ring.
        let fill = isPressed && live ? ink.pressedFill : (isHovered || isFocused) && live ? ink.hoverFill : ink.fill
        layer?.backgroundColor = fill.cgColor
        layer?.borderWidth = style == .secondary ? hairline : 0
        layer?.borderColor = ink.border.cgColor
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        paint()
    }

    override var intrinsicContentSize: NSSize { NSSize(width: fittingWidth, height: height) }

    override func layout() {
        super.layout()
        let height = ceil(label.intrinsicContentSize.height)
        label.frame = CGRect(x: 0, y: (bounds.height - height) / 2, width: bounds.width, height: height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseDown(with event: NSEvent) { isPressed = true }
    override func mouseDragged(with event: NSEvent) { isPressed = bounds.contains(convert(event.locationInWindow, from: nil)) }

    override func mouseUp(with event: NSEvent) {
        isPressed = false
        // On release, inside: dragging away cancels the click.
        if isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) { onClick() }
    }

    /// False keeps the keys where they are (a picker's search field): a click on it does not take them.
    var takesKeyFocus = true

    override var acceptsFirstResponder: Bool { isEnabled && takesKeyFocus }
    override var canBecomeKeyView: Bool { isEnabled && takesKeyFocus }

    /// Keyboard focus, drawn as the hover fill.
    private var isFocused = false { didSet { if isFocused != oldValue { paint() } } }

    override func becomeFirstResponder() -> Bool {
        let took = super.becomeFirstResponder()
        if took { isFocused = true }
        return took
    }

    override func resignFirstResponder() -> Bool {
        let gave = super.resignFirstResponder()
        if gave { isFocused = false }
        return gave
    }

    override func keyDown(with event: NSEvent) {
        guard isEnabled, !isHiddenOrHasHiddenAncestor else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 36, 76, 49: if !event.isARepeat { onClick() } // Return, keypad Enter, Space
        default: super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onClick()
        return true
    }
}
