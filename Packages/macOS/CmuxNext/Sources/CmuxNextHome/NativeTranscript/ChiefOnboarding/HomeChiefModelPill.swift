import AppKit
import CmuxNextCompat
import CmuxNextDesign

/// The one control for Chief's engine in Meet Chief: a Liquid Glass capsule with the harness's mark, the model
/// ("Claude Opus 5.5"), its effort and permission mode ("High · Bypass") and a chevron. A click opens the model
/// picker (``HomeChiefModelPicker``), which sets the harness, model, reasoning and permissions in one place.
///
/// The glass is the app's own (``GlassPanelView``): interactive `NSGlassEffectView` on macOS 26, the
/// `NSVisualEffectView` blur with a hairline before it, and under Reduce Transparency an opaque raised fill with a
/// device-pixel rim. The text keeps the card's inks, which hold 4.5:1 on either glass.
final class HomeChiefModelPill: NSView {
    private let glass = GlassPanelView(style: .regular, cornerRadius: 15, interactive: true)
    private let solid = NSView()
    private let mark = NSImageView()
    private let primary = ChromeLabel(labelWithString: "")
    private let secondary = ChromeLabel(labelWithString: "")
    private let chevron = NSImageView()
    private var harness: String?
    private var scale: CGFloat = 1
    private var ink = HomeChiefOnboardingInk.dark
    private var isHovered = false { didSet { if isHovered != oldValue { paint() } } }
    private var isPressed = false { didSet { if isPressed != oldValue { paint(); press() } } }
    /// The picker is open from this pill: it shows pressed-in.
    var isOpen = false { didSet { if isOpen != oldValue { paint() } } }
    var onClick: () -> Void = {}
    private var transparencyObserver: MainActorObservation?

    static let height: CGFloat = 30
    static let padLeading: CGFloat = 10
    static let padTrailing: CGFloat = 11
    static let markSide: CGFloat = 16
    static let gap: CGFloat = 7

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        solid.wantsLayer = true
        addSubview(solid)
        addSubview(glass)
        mark.imageScaling = .scaleProportionallyDown
        chevron.image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)
        chevron.imageScaling = .scaleProportionallyDown
        for label in [primary, secondary] { label.isSelectable = false; label.setAccessibilityElement(false) }
        for view in [mark, primary, secondary, chevron] as [NSView] { addSubview(view) }
        // Keyboard focus shows as the pill's own veil, never the system's blue ring.
        focusRingType = .none
        setAccessibilityElement(true)
        setAccessibilityRole(.popUpButton)
        // Reduce Transparency (the system's and the app's override) posts on the workspace's center, not `.default`.
        transparencyObserver = MainActorObservation(NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                                    center: NSWorkspace.shared.notificationCenter) { [weak self] in self?.paint() }
        applyScale(1)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    private var reducesTransparency: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }

    /// Shows `engine`'s harness, model and effort with `mode`.
    func show(engine: HomeChiefOnboardingEngine?, mode: ChiefPermissionModeName) {
        let id = engine?.harness ?? HomeChiefOnboardingEngine.particle
        if id != harness {
            harness = id
            applyMark()
        }
        primary.stringValue = engine?.shortModelTitle ?? ""
        secondary.stringValue = [engine?.effortTitle, mode.title].compactMap { $0 }.joined(separator: " · ")
        setAccessibilityLabel(HomeChiefOnboardingStrings.pillAccessibility(model: primary.stringValue, detail: secondary.stringValue))
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    func applyScale(_ scale: CGFloat) {
        self.scale = scale
        glass.cornerRadius = Self.height * scale / 2
        solid.layer?.cornerRadius = Self.height * scale / 2 // radius-allow: a capsule
        primary.font = .systemFont(ofSize: TypeScale.Base.body * scale, weight: TypeScale.emphasis)
        secondary.font = .systemFont(ofSize: TypeScale.Base.detail * scale)
        chevron.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9 * scale, weight: .semibold)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        self.ink = ink
        applyMark()
        paint()
    }

    private func applyMark() {
        mark.image = harness.flatMap { HomeChiefHarnessMark.image(for: $0, side: Self.markSide, dark: ink.isDark) }
        mark.contentTintColor = ink.text
    }

    private var hairline: CGFloat { 1 / max(1, window?.backingScaleFactor ?? 2) }

    private func paint() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let opaque = reducesTransparency
        glass.isHidden = opaque
        solid.isHidden = !opaque && !isHovered && !isPressed && !isOpen && !isFocused
        // Opaque: the raised fill with its rim. Over glass: only the hover, focus and pressed veil, so the glass stays
        // the one depth cue (no border on top of a glass edge, no focus ring around it).
        let veil = isPressed || isOpen ? ink.selection : ink.hover
        solid.layer?.backgroundColor = (opaque ? (isPressed || isOpen ? ink.insetStrong : isFocused ? ink.inset : ink.raised) : veil).cgColor
        solid.layer?.borderColor = ink.separatorStrong.cgColor
        solid.layer?.borderWidth = opaque ? hairline : 0
        primary.textColor = ink.text
        secondary.textColor = ink.secondary
        chevron.contentTintColor = ink.secondary
    }

    /// The press: 0.97 on the way in, back on release, on the Home motion gate.
    private func press() {
        guard let layer else { return }
        let bounds = layer.bounds
        let scaled = CATransform3DConcat(CATransform3DConcat(CATransform3DMakeTranslation(-bounds.midX, -bounds.midY, 0),
                                                             CATransform3DMakeScale(0.97, 0.97, 1)),
                                         CATransform3DMakeTranslation(bounds.midX, bounds.midY, 0))
        let target = isPressed ? scaled : CATransform3DIdentity
        guard Motion.canAnimate(in: self) else { layer.sublayerTransform = target; return }
        let animation = CABasicAnimation(keyPath: "sublayerTransform")
        animation.fromValue = NSValue(caTransform3D: layer.presentation()?.sublayerTransform ?? layer.sublayerTransform)
        animation.toValue = NSValue(caTransform3D: target)
        animation.duration = 0.15
        animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0, 1)
        layer.sublayerTransform = target
        layer.add(animation, forKey: "press")
    }

    var fittingWidth: CGFloat {
        let s = scale
        let text = ceil(primary.naturalSize.width) + (secondary.stringValue.isEmpty ? 0 : Self.gap * s + ceil(secondary.naturalSize.width))
        return ceil(Self.padLeading * s + Self.markSide * s + Self.gap * s + text + Self.gap * s + 10 * s + Self.padTrailing * s)
    }

    var height: CGFloat { Self.height * scale }

    override var intrinsicContentSize: NSSize { NSSize(width: fittingWidth, height: height) }

    override func layout() {
        super.layout()
        let s = scale
        glass.frame = bounds
        solid.frame = bounds
        var x = Self.padLeading * s
        let side = Self.markSide * s
        mark.frame = CGRect(x: x, y: (bounds.height - side) / 2, width: side, height: side)
        x += side + Self.gap * s
        let chevronWidth = 10 * s
        let available = max(0, bounds.width - x - Self.gap * s - chevronWidth - Self.padTrailing * s)
        let primarySize = primary.naturalSize
        let primaryWidth = min(ceil(primarySize.width), available)
        primary.frame = CGRect(x: x, y: (bounds.height - primarySize.height) / 2, width: primaryWidth, height: primarySize.height)
        x += primaryWidth + Self.gap * s
        let secondarySize = secondary.naturalSize
        let secondaryWidth = max(0, min(ceil(secondarySize.width), bounds.width - x - Self.gap * s - chevronWidth - Self.padTrailing * s))
        secondary.frame = CGRect(x: x, y: (bounds.height - secondarySize.height) / 2 + 0.5 * s, width: secondaryWidth, height: secondarySize.height)
        chevron.frame = CGRect(x: bounds.width - Self.padTrailing * s - chevronWidth, y: (bounds.height - 12 * s) / 2, width: chevronWidth,
                               height: 12 * s)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        paint()
    }

    // MARK: Pointer and keys

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseDown(with event: NSEvent) { isPressed = true }
    override func mouseDragged(with event: NSEvent) { isPressed = bounds.contains(convert(event.locationInWindow, from: nil)) }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        isPressed = false
        if inside { onClick() }
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }

    /// Keyboard focus: the pill's veil, as hover draws it.
    private(set) var isFocused = false { didSet { if isFocused != oldValue { paint() } } }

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
        // Space, Return and Down open the picker, as a pop-up button does.
        if [49, 36, 76, 125].contains(event.keyCode) { onClick() } else { super.keyDown(with: event) }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick()
        return true
    }

    /// The pill on screen (the picker's anchor).
    var screenFrame: CGRect? {
        guard let window else { return nil }
        return window.convertToScreen(convert(bounds, to: nil))
    }
}

/// A permission mode with its short title, so the pill takes the mode without importing the model's rules.
struct ChiefPermissionModeName: Equatable {
    var title: String
}
