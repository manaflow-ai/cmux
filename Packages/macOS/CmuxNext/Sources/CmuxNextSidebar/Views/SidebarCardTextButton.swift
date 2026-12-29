import AppKit
import CmuxNextDesign

/// A small text button in a sidebar card's corner (UPDATE-CARD-CLOSE, Lawrence 2026-10-14: "need a
/// more explicit button"): the update cards' "Hide", which says what one click does where a bare x
/// did not. Caption text in the theme's secondary color, primary with the hover fill under the
/// pointer; a button for VoiceOver (its label can say more than the text) and for Full Keyboard
/// Access (Tab, then Space or Return), with the theme's focus ring. A mouse click never takes the
/// keyboard focus: the card hides after the click, and the focus must not stay on a hidden button.
final class SidebarCardTextButton: NSView {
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

    private struct LayoutKey: Equatable {
        let size: CGSize
        let spacing: CGFloat
        let cornerRadius: CGFloat
        let labelHeight: CGFloat
    }

    private struct LayerKey: Equatable {
        let background: ColorKey
        let border: ColorKey
        let borderWidth: CGFloat
        let ink: ColorKey
        let scale: CGFloat
    }

    var onPress: (() -> Void)?
    private let label = ChromeLabel(labelWithString: "")
    private var isHovered = false { didSet { if isHovered != oldValue { needsDisplay = true } } }
    private var isPressed = false { didSet { if isPressed != oldValue { needsDisplay = true } } }
    private var isKeyFocused = false { didSet { if isKeyFocused != oldValue { needsDisplay = true } } }
    private lazy var keyRepaint = KeyWindowRepaint(self)
    private var trackingArea: NSTrackingArea?
    private var hasConfigured = false
    private var configuredTitle: String?
    private var configuredHelp: String?
    private var cachedWidth: (text: String, font: NSFont, width: CGFloat)?
    private var cachedHeight: (text: String, font: NSFont, height: CGFloat)?
    private var appliedLayoutKey: LayoutKey?
    private var appliedLayerKey: LayerKey?
    var measureLabel: (@MainActor (ChromeLabel) -> (width: CGFloat, height: CGFloat))?
    var measureNaturalWidth: @MainActor (ChromeLabel) -> CGFloat = { ceil($0.naturalSize.width) }
    var measureIntrinsicHeight: @MainActor (ChromeLabel) -> CGFloat = { ceil($0.intrinsicContentSize.height) }
    var onConfigure: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?
    var onApplyLayer: (@MainActor () -> Void)?
    var onUpdateLayer: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        focusRingType = .none
        layer?.cornerCurve = .continuous
        label.lineBreakMode = .byClipping
        label.maximumNumberOfLines = 1
        // VoiceOver reads the button, not its text twice.
        label.setAccessibilityElement(false)
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    static var font: NSFont { Typography.cardButton }
    static var height: CGFloat { ceil(font.boundingRectForFont.height) + Metrics.space1 }

    /// `title` drawn; VoiceOver reads `help` as the label (nil: the title). No tooltip: the button shows its title
    /// (a1315's cut 2).
    func configure(title: String, help: String?) {
        guard !hasConfigured || title != configuredTitle || help != configuredHelp || label.stringValue != title else { return }
        hasConfigured = true
        configuredTitle = title
        configuredHelp = help
        if label.stringValue != title {
            label.stringValue = title
            cachedWidth = nil
            cachedHeight = nil
            appliedLayoutKey = nil
        }
        setAccessibilityLabel(help ?? title)
        setAccessibilityHelp(nil)
        onConfigure?()
        needsLayout = true
        needsDisplay = true
    }

    /// The drawn text.
    var title: String { label.stringValue }

    private func resolvedLabelWidth(font: NSFont) -> CGFloat {
        let text = label.stringValue
        if let cached = cachedWidth, cached.text == text, cached.font == font { return cached.width }
        if label.font != font { label.font = font }
        if let measureLabel {
            let measured = measureLabel(label)
            cachedWidth = (text, font, measured.width)
            cachedHeight = (text, font, measured.height)
            return measured.width
        }
        let width = measureNaturalWidth(label)
        cachedWidth = (text, font, width)
        return width
    }

    private func resolvedLabelHeight(font: NSFont) -> CGFloat {
        let text = label.stringValue
        if let cached = cachedHeight, cached.text == text, cached.font == font { return cached.height }
        if label.font != font { label.font = font }
        if let measureLabel {
            let measured = measureLabel(label)
            cachedWidth = (text, font, measured.width)
            cachedHeight = (text, font, measured.height)
            return measured.height
        }
        let height = measureIntrinsicHeight(label)
        cachedHeight = (text, font, height)
        return height
    }

    /// The width the text needs, with the hover fill's inset on both sides.
    var fittingWidth: CGFloat {
        let font = Self.font
        if label.font != font { label.font = font }
        return resolvedLabelWidth(font: font) + 2 * Metrics.space1
    }

    override func layout() {
        super.layout()
        let font = Self.font
        if label.font != font { label.font = font }
        let spacing = Metrics.space1
        let cornerRadius = Metrics.buttonCornerRadius
        let h = resolvedLabelHeight(font: font)
        let key = LayoutKey(size: bounds.size, spacing: spacing, cornerRadius: cornerRadius, labelHeight: h)
        if appliedLayoutKey == key { return }
        if layer?.cornerRadius != cornerRadius { layer?.cornerRadius = cornerRadius }
        let nextFrame = NSRect(x: spacing, y: (bounds.height - h) / 2, width: max(0, bounds.width - 2 * spacing), height: h)
        if label.frame != nextFrame { label.frame = nextFrame }
        appliedLayoutKey = key
        onLayoutPass?()
    }

    override func updateLayer() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let background: NSColor = isPressed ? Palette.pressedFill : isHovered ? Palette.hoverFill : .clear
            let border = Palette.focusRing
            let borderWidth = KeyWindowRepaint.showsFocus(self, focused: isKeyFocused) ? Metrics.lineWidth(1.5) : 0
            let ink = isHovered || isPressed ? Palette.textPrimary : Palette.textSecondary
            let key: LayerKey?
            if let bgKey = ColorKey(background, in: effectiveAppearance),
               let borderKey = ColorKey(border, in: effectiveAppearance),
               let inkKey = ColorKey(ink, in: effectiveAppearance) {
                key = LayerKey(background: bgKey, border: borderKey, borderWidth: borderWidth, ink: inkKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedLayerKey == key { return }
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer?.backgroundColor = background.cgColor
                layer?.borderColor = border.cgColor
                if layer?.borderWidth != borderWidth { layer?.borderWidth = borderWidth }
            }
            label.textColor = ink
            appliedLayerKey = key
            onApplyLayer?()
            onUpdateLayer?()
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
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            super.mouseDown(with: event)
            return
        }
        isPressed = true
    }

    /// Acts on release inside, like a button.
    override func mouseUp(with event: NSEvent) {
        guard isPressed else { return }
        isPressed = false
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        press()
    }

    override func viewDidHide() {
        super.viewDidHide()
        isHovered = false
        isPressed = false
    }

    /// A press (click, Space, Return, VoiceOver). The card hides after it: a keyboard focus here
    /// moves on first, so it never stays on a hidden button.
    func press() {
        if window?.firstResponder === self { window?.selectNextKeyView(nil) }
        onPress?()
    }

    /// A right click on the button shows its card's menu (remind me later), the first one up the
    /// view tree.
    override func menu(for event: NSEvent) -> NSMenu? {
        var view = superview
        while let current = view {
            if let menu = current.menu(for: event) { return NSMenu.withoutSystemItems(menu) }
            view = current.superview
        }
        return nil
    }

    override func accessibilityPerformPress() -> Bool {
        press()
        return true
    }

    override var acceptsFirstResponder: Bool {
        guard NSApp.isFullKeyboardAccessEnabled else { return false }
        let mouse: Set<NSEvent.EventType> = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp]
        return !(NSApp.currentEvent.map { mouse.contains($0.type) } ?? false)
    }

    override var canBecomeKeyView: Bool { acceptsFirstResponder && !isHiddenOrHasHiddenAncestor }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        keyRepaint.track()
    }

    override func becomeFirstResponder() -> Bool {
        isKeyFocused = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        isKeyFocused = false
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard SidebarUpdateToggle.isActivationKey(event) else { return super.keyDown(with: event) }
        press()
    }
}
