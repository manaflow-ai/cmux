import AppKit
import CmuxNextDesign

/// Allow and Deny for a sidebar row whose chat's one pending tool permission the App can answer (the
/// Needs You tray, a Priority row; cmuxterm-hq#7794): Allow on a quiet resting fill, Deny quieter
/// still, each with the key that presses it while the row has the focus (Y, N; ``SidebarAnswerKey``),
/// as the agent pane's permission card shows its keys. The App answers; the row only asks.
final class SidebarAnswerButtons: NSView {
    /// Allow (true) or Deny (false) pressed.
    var onAnswer: ((Bool) -> Void)?
    /// The prompt the buttons answer (its chat and request). A press answers only the prompt it began
    /// on: a new target (the prompt ended, the slot shows another chat) drops a press in flight.
    var target: String? {
        didSet { if target != oldValue { allow.cancelPress(); deny.cancelPress() } }
    }
    let allow = SidebarAnswerButton(title: Strings.answerAllow, key: "Y", label: Strings.answerAllowLabel, prominent: true)
    let deny = SidebarAnswerButton(title: Strings.answerDeny, key: "N", label: Strings.answerDenyLabel, prominent: false)

    override init(frame: NSRect) {
        super.init(frame: frame)
        for button in [allow, deny] { addSubview(button) }
        allow.onPress = { [weak self] in self?.onAnswer?(true) }
        deny.onPress = { [weak self] in self?.onAnswer?(false) }
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// The width both buttons take, side by side with a small gap: Deny first, Allow at the trailing edge.
    var naturalWidth: CGFloat { ceil(allow.naturalSize.width) + Metrics.space1 + ceil(deny.naturalSize.width) }
    var naturalHeight: CGFloat { max(allow.naturalSize.height, deny.naturalSize.height) }

    override func layout() {
        super.layout()
        let a = allow.naturalSize, d = deny.naturalSize
        allow.frame = NSRect(x: bounds.width - ceil(a.width), y: (bounds.height - a.height) / 2, width: ceil(a.width), height: a.height)
        deny.frame = NSRect(x: allow.frame.minX - Metrics.space1 - ceil(d.width), y: (bounds.height - d.height) / 2,
                            width: ceil(d.width), height: d.height)
    }
}

/// One of ``SidebarAnswerButtons``: its title, then its key in the caption's ink, on a chip sized to
/// its text. The pointer over it lifts the fill, a press darkens it (the sidebar's chrome fills).
final class SidebarAnswerButton: NSView {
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
        let title: ColorKey
        let key: ColorKey
    }

    private struct MeasureCache {
        let titleFont: NSFont?
        let keyFont: NSFont?
        let titleSize: NSSize
        let keySize: NSSize
    }

    var onPress: (() -> Void)?
    private let title = SidebarRowView.label(font: SidebarStyle.subtitleFont)
    private let keyLabel = SidebarRowView.label(font: Typography.caption)
    private let prominent: Bool
    private var hovering = false, pressing = false
    private var pointerHover: PointerHover?
    private var cachedMeasure: MeasureCache?
    private var appliedInkKey: InkKey?
    var measureLabels: @MainActor (ChromeLabel, ChromeLabel) -> (title: NSSize, key: NSSize) = {
        ($0.naturalSize, $1.naturalSize)
    }
    var onApplyInk: (@MainActor () -> Void)?

    init(title text: String, key: String, label: String, prominent: Bool) {
        self.prominent = prominent
        super.init(frame: .zero)
        wantsLayer = true
        title.setString(text)
        keyLabel.setString(key)
        [title, keyLabel].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
        setAccessibilityHelp(Strings.answerKeyHelp(key))
        pointerHover = PointerHover(self) { [weak self] hovering in
            guard let self, self.hovering != hovering else { return }
            self.hovering = hovering
            self.needsDisplay = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    private func measuredLabelSizes() -> (title: NSSize, key: NSSize) {
        let titleFont = title.font
        let keyFont = keyLabel.font
        if let cached = cachedMeasure, cached.titleFont == titleFont, cached.keyFont == keyFont {
            return (cached.titleSize, cached.keySize)
        }
        let measured = measureLabels(title, keyLabel)
        cachedMeasure = MeasureCache(titleFont: titleFont, keyFont: keyFont, titleSize: measured.title, keySize: measured.key)
        return measured
    }

    /// The title and keycap with the side padding a quiet chip takes.
    var naturalSize: NSSize {
        let (t, k) = measuredLabelSizes()
        return NSSize(width: ceil(t.width) + Metrics.space1 + ceil(k.width) + 2 * Metrics.space2,
                      height: ceil(max(t.height, k.height)) + Metrics.space1)
    }

    override func accessibilityPerformPress() -> Bool {
        guard let onPress, !isHiddenOrHasHiddenAncestor else { return false }
        onPress()
        return true
    }

    /// A click in a window that is not key answers too, as the row's own buttons do.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        !isHidden && frame.contains(point) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        pressing = true
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard pressing else { return }
        pressing = false
        needsDisplay = true
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPress?() }
    }

    /// Drops a press in flight: its release answers nothing.
    func cancelPress() {
        guard pressing else { return }
        pressing = false
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let (t, k) = measuredLabelSizes()
        let titleFrame = NSRect(x: Metrics.space2, y: (bounds.height - t.height) / 2, width: ceil(t.width), height: t.height)
        if title.frame != titleFrame { title.frame = titleFrame }
        let keyFrame = NSRect(x: titleFrame.maxX + Metrics.space1, y: (bounds.height - k.height) / 2,
                              width: ceil(k.width), height: k.height)
        if keyLabel.frame != keyFrame { keyLabel.frame = keyFrame }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    nonisolated override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        performWithTheme {
            let titleColor = prominent ? Palette.textPrimary : Palette.textSecondary
            let keyColor = Palette.textTertiary
            let inkKey: InkKey?
            if let tKey = ColorKey(titleColor, in: effectiveAppearance),
               let kKey = ColorKey(keyColor, in: effectiveAppearance) {
                inkKey = InkKey(title: tKey, key: kKey)
            } else {
                inkKey = nil
            }
            if inkKey == nil || appliedInkKey != inkKey {
                title.setColor(titleColor)
                keyLabel.setColor(keyColor)
                appliedInkKey = inkKey
                onApplyInk?()
            }
            guard let layer else { return }
            if layer.cornerRadius != Metrics.buttonCornerRadius { layer.cornerRadius = Metrics.buttonCornerRadius }
            if layer.cornerCurve != .continuous { layer.cornerCurve = .continuous }
            let rest = prominent ? Palette.badgeFill : nil
            let fill = pressing ? Palette.pressedFill
                : hovering && DesignSettings.shared.showsHoverFills ? (rest == nil ? Palette.hoverFill : ChromeHover.raisedHoverFill) : rest
            ChromeHover.paint(layer, fill, animated: window != nil, pressed: pressing)
        }
    }
}
