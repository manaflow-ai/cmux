import AppKit
import CmuxNextDesign

/// A button of Meet Chief's card, in the lab's pill shapes (outputs/2026-12-07-chief-onboarding, inline): the
/// filled primary (Continue, Start chatting) and the hairlined secondary (Back), 29 points high; the quiet text
/// button (Skip), 28; a small link (Open Settings); or one segment of a picker (a density, the text size's minus and
/// plus), 23 points in its track, raised while it is the one picked; or a setup row's action (Install, Sign in with
/// Claude), 24 points, filled in the text colour (outputs/2026-12-09-chief-onboarding-harnesses `.btn-row.is-fg`). Drawn as a layer, not a bezel NSButton, which
/// turns gray when the window is not key and reads as disabled. It lights under the pointer, darkens while pressed,
/// and runs `onClick` on a click released inside it, on VoiceOver's press, and on Return while it has keyboard focus
/// (Home sends Space, like every printable key, to the message box first).
final class HomeChiefOnboardingButton: NSView {
    enum Style { case primary, secondary, quiet, link, segment, row }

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
    struct PaintState: Equatable {
        let isSegmentOn: Bool
        let textColor: CGColor
        let backgroundColor: CGColor
        let borderWidth: CGFloat
        let borderColor: CGColor
        let shadowOpacity: Float
    }
    struct LayoutKey: Equatable {
        let boundsSize: NSSize
        let labelFont: NSFont?
        let isEmpty: Bool
        let cornerRadius: CGFloat
        let isSegmentOn: Bool
    }
    private static let segmentShadowColor = NSColor.black.withAlphaComponent(0.16).cgColor

    var title: String {
        get { label.stringValue }
        set {
            guard label.stringValue != newValue else { return }
            label.stringValue = newValue
            cachedLayoutKey = nil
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
    private var tracking: NSTrackingArea?
    private(set) var appliedScale: CGFloat?
    private(set) var appliedPaintState: PaintState?
    private(set) var cachedTitleWidth: (text: String, font: NSFont?, width: CGFloat)?
    private(set) var cachedLabelHeight: (font: NSFont?, isEmpty: Bool, height: CGFloat)?
    private(set) var cachedLayoutKey: LayoutKey?
    private(set) var cachedShadowKey: (size: CGSize, radius: CGFloat)?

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
        case .row: 24
        }
    }

    /// The room either side of the title.
    private var padding: CGFloat {
        switch style {
        case .primary: 14
        case .secondary: 12
        case .segment: 9
        case .row: 10
        case .quiet: 8
        case .link: 6
        }
    }

    var height: CGFloat { Self.height(style) * scale }

    /// The button's width: its title with room either side.
    var fittingWidth: CGFloat {
        let text = label.stringValue
        let font = label.font
        let width: CGFloat
        if let cached = cachedTitleWidth, cached.text == text, cached.font == font {
            width = cached.width
        } else {
            width = ceil(label.attributedStringValue.size().width)
            cachedTitleWidth = (text, font, width)
        }
        return width + 2 * padding * scale
    }

    /// One device pixel.
    private var hairline: CGFloat { 1 / max(1, window?.backingScaleFactor ?? WindowlessScale.current ?? 2) }

    func applyScale(_ scale: CGFloat) {
        guard appliedScale != scale else { return }
        appliedScale = scale
        self.scale = scale
        applyFont()
        let radius: CGFloat = switch style {
        case .primary, .secondary, .quiet, .row: height / 2 // radius-allow: the Meet Chief lab's capsule buttons
        // Concentric with its 8 point track, 2 points in.
        case .segment, .link: 6 * scale // radius-allow: a concentric child of its 8 pt segment track
        }
        if let layer, layer.cornerRadius != radius { layer.cornerRadius = radius }
        cachedLayoutKey = nil
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private func applyFont() {
        let size = (style == .primary ? TypeScale.Base.body : TypeScale.Base.detail) * scale
        let emphasis = style == .primary || style == .row || (style == .segment && isOn)
        let font = NSFont.systemFont(ofSize: size, weight: emphasis ? TypeScale.emphasis : TypeScale.regular)
        if label.font != font {
            label.font = font
            cachedLayoutKey = nil
        }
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
        let live = isEnabled
        let segmentOn = style == .segment && isOn
        let textNSColor = segmentOn ? onText : (isHovered && live ? ink.hoverText : ink.text)
        let bgColor = segmentOn
            ? onFill.cgColor
            : (isPressed && live ? ink.pressedFill : isHovered && live ? ink.hoverFill : ink.fill).cgColor
        let borderWidth: CGFloat = segmentOn ? hairline : (style == .secondary ? hairline : 0)
        let borderColor = ink.border.cgColor
        let shadowOpacity: Float = segmentOn ? 1 : 0
        let state = PaintState(isSegmentOn: segmentOn, textColor: textNSColor.cgColor, backgroundColor: bgColor,
                               borderWidth: borderWidth, borderColor: borderColor, shadowOpacity: shadowOpacity)
        guard appliedPaintState != state else {
            if segmentOn { updateShadowPath() }
            return
        }
        appliedPaintState = state
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if label.textColor != textNSColor { label.textColor = textNSColor }
        if layer?.backgroundColor != bgColor { layer?.backgroundColor = bgColor }
        if layer?.borderWidth != borderWidth { layer?.borderWidth = borderWidth }
        if layer?.borderColor != borderColor { layer?.borderColor = borderColor }
        if segmentOn {
            if layer?.shadowOpacity != 1 { layer?.shadowOpacity = 1 }
            if layer?.shadowColor != Self.segmentShadowColor { layer?.shadowColor = Self.segmentShadowColor }
            let offset = CGSize(width: 0, height: -1)
            if layer?.shadowOffset != offset { layer?.shadowOffset = offset }
            if layer?.shadowRadius != 1 { layer?.shadowRadius = 1 }
            updateShadowPath()
            return
        }
        if layer?.shadowOpacity != 0 { layer?.shadowOpacity = 0 }
        if layer?.shadowPath != nil { layer?.shadowPath = nil }
        cachedShadowKey = nil
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        paint()
    }

    override var intrinsicContentSize: NSSize { NSSize(width: fittingWidth, height: height) }

    private func updateShadowPath() {
        guard style == .segment, isOn, let layer, bounds.width > 0, bounds.height > 0 else {
            if layer?.shadowPath != nil { layer?.shadowPath = nil }
            cachedShadowKey = nil
            return
        }
        let radius = min(layer.cornerRadius, min(bounds.width, bounds.height) / 2)
        if cachedShadowKey?.size == bounds.size, cachedShadowKey?.radius == radius, layer.shadowPath != nil {
            return
        }
        cachedShadowKey = (bounds.size, radius)
        layer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    override func layout() {
        super.layout()
        let font = label.font
        let isEmpty = label.stringValue.isEmpty
        let segmentOn = style == .segment && isOn
        let key = LayoutKey(boundsSize: bounds.size, labelFont: font, isEmpty: isEmpty,
                            cornerRadius: layer?.cornerRadius ?? 0, isSegmentOn: segmentOn)
        guard cachedLayoutKey != key else { return }
        cachedLayoutKey = key
        let labelHeight: CGFloat
        if let cached = cachedLabelHeight, cached.font == font, cached.isEmpty == isEmpty {
            labelHeight = cached.height
        } else {
            labelHeight = ceil(label.intrinsicContentSize.height)
            cachedLabelHeight = (font, isEmpty, labelHeight)
        }
        let labelFrame = CGRect(x: 0, y: (bounds.height - labelHeight) / 2, width: bounds.width, height: labelHeight)
        if label.frame != labelFrame { label.frame = labelFrame }
        updateShadowPath()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeAlways])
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

    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled }
    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        guard bounds.width > 0, bounds.height > 0, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let radius = max(0, min(layer?.cornerRadius ?? 0, min(bounds.width, bounds.height) / 2))
        if radius > 0 {
            ctx.addPath(CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.fillPath()
        } else {
            ctx.fill(bounds)
        }
    }

    override func keyDown(with event: NSEvent) {
        guard isEnabled, !isHiddenOrHasHiddenAncestor else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 36, 76: if !event.isARepeat { onClick() } // Return, keypad Enter
        default: super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onClick()
        return true
    }
}
