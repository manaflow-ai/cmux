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
    /// The keyboard is on it (it has the keys, or it is a picker's cursor): it takes its pressed fill, never a
    /// focus ring.
    var showsFocus = false { didSet { if showsFocus != oldValue { paint() } } }
    /// False: a click does not give it the keys (a segment in a picker, whose search field keeps them).
    var takesKeyboard = true
    /// A key it does not act on itself (the arrows, Tab, Esc), for the view that owns the keyboard's order; true
    /// when taken.
    var onKey: (NSEvent) -> Bool = { _ in false }

    init(style: Style, title: String) {
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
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
            // The cursor on the picked segment: its hairline grows to a point in the text's ink, thinned.
            layer?.borderWidth = showsFocus ? 1 : hairline
            layer?.borderColor = (showsFocus ? onText.withAlphaComponent(0.34) : ink.border).cgColor
            layer?.shadowOpacity = 1
            layer?.shadowColor = NSColor.black.withAlphaComponent(0.16).cgColor
            layer?.shadowOffset = CGSize(width: 0, height: -1)
            layer?.shadowRadius = 1
            return
        }
        layer?.shadowOpacity = 0
        let focused = showsFocus && live
        label.textColor = (isHovered || focused) && live ? ink.hoverText : ink.text
        let fill = (isPressed || focused) && live ? ink.pressedFill : isHovered && live ? ink.hoverFill : ink.fill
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

    override var acceptsFirstResponder: Bool { isEnabled && takesKeyboard }
    override var canBecomeKeyView: Bool { isEnabled && takesKeyboard }
    /// No system focus ring: the keyboard's place shows as the button's own fill.
    override var focusRingType: NSFocusRingType {
        get { .none }
        set {}
    }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        // A click also makes it the first responder: only the keyboard's arrival shows.
        if became { showsFocus = NSApp.currentEvent?.isPointerPress != true }
        return became
    }

    override func resignFirstResponder() -> Bool {
        showsFocus = false
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard isEnabled, !isHiddenOrHasHiddenAncestor else { return super.keyDown(with: event) }
        showsFocus = true
        switch event.keyCode {
        case 36, 76, 49: if !event.isARepeat { onClick() } // Return, keypad Enter, Space
        default: if !onKey(event) { super.keyDown(with: event) }
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onClick()
        return true
    }
}

extension NSEvent {
    /// A pointer's press or release: a click, not a key, made a view the first responder.
    var isPointerPress: Bool {
        switch type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp: true
        default: false
        }
    }
}
