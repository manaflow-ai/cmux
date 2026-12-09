import AppKit
import CmuxNextDesign

/// A control of Meet Chief drawn on glass: the model pill (``HomeChiefModelPill``) and the Particle-1 option of a
/// Mac with nothing connected (``HomeChiefOnboardingParticleOption``). It holds what the two share: the surface, the
/// press, the pointer and the keys. A subclass puts its content in ``body`` and paints it in ``paintContent()``.
///
/// The surface is Liquid Glass on macOS 26 (`NSGlassEffectView`, the interactive kind); before that, the regular
/// material in the same shape with a hairline. Under Reduce Transparency it is an opaque shape with the same
/// hairline. It presses in a little while held and acts on release inside it.
class HomeChiefGlassControl: NSView, ReduceTransparencyFollower {
    var onClick: () -> Void = {}

    /// What scales while pressed: the material and everything on it.
    let body = NSView()
    private let glass: GlassPanelView
    /// The opaque shape under Reduce Transparency, and the hover veil over the glass.
    private let solid = NSView()
    private(set) var ink = HomeChiefOnboardingInk.dark
    private var isHovered = false { didSet { if isHovered != oldValue { paint() } } }
    private var isPressed = false { didSet { if isPressed != oldValue { press() } } }
    /// The keyboard is on it: it takes the selection's fill, never a focus ring.
    private(set) var showsFocus = false { didSet { if showsFocus != oldValue { paint() } } }
    /// A key it does not act on itself (the arrows, Tab, Esc), for the view that owns the keyboard's order; true
    /// when taken.
    var onKey: (NSEvent) -> Bool = { _ in false }
    /// How far it presses in (Emil: 0.96 to 0.98, never lower; a large control moves less).
    private let pressed: CGFloat
    /// The key codes that click it while it has the keyboard: Return, Space and the keypad's Enter.
    var keys: Set<UInt16> = [36, 49, 76]
    /// The surface's corner radius.
    var cornerRadius: CGFloat { didSet { if cornerRadius != oldValue { applyRadius() } } }

    init(cornerRadius: CGFloat, pressed: CGFloat = 0.97) {
        self.cornerRadius = cornerRadius
        self.pressed = pressed
        glass = Glass.makePanel(style: .regular, cornerRadius: cornerRadius, interactive: true)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        body.wantsLayer = true
        addSubview(body)
        // The glass alone, with no theme tint: the text on it keeps its contrast in the light and the dark look.
        glass.tintColor = nil
        glass.translatesAutoresizingMaskIntoConstraints = true
        body.addSubview(glass)
        solid.wantsLayer = true
        solid.layer?.cornerCurve = .continuous
        body.addSubview(solid)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        applyRadius()
        ReduceTransparency.shared.register(following: self)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    private func applyRadius() {
        glass.cornerRadius = cornerRadius
        solid.layer?.cornerRadius = cornerRadius // radius-allow: the glass control's own shape, set by its subclass
    }

    /// The control's inks, dark or light as the surface behind it (caller resolves them inside `performWithTheme`).
    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        self.ink = ink
        // The glass draws in the look its ink was measured for, whatever the window's own appearance.
        appearance = NSAppearance(named: ink.isDark ? .darkAqua : .aqua)
        paint()
    }

    func reduceTransparencyChanged() { paint() }

    var hairline: CGFloat { 1 / max(1, window?.backingScaleFactor ?? 2) }

    /// Paints the surface, then the subclass's content.
    final func paint() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let opaque = ReduceTransparency.shared.isEnabled
        glass.isHidden = opaque
        let lit = isHovered || showsFocus
        solid.isHidden = !opaque && !lit
        // Opaque: the raised fill with a hairline. On the material (which draws its own hairline before macOS 26):
        // nothing but the hover veil, or the selection's fill while the keyboard is on it.
        let fill: NSColor = opaque ? (lit ? ink.raised.blended(withFraction: showsFocus ? 0.8 : 0.5, of: ink.card) ?? ink.raised : ink.raised)
            : showsFocus ? ink.selection : ink.hover
        solid.layer?.backgroundColor = fill.cgColor
        solid.layer?.borderWidth = opaque ? hairline : 0
        solid.layer?.borderColor = (opaque && showsFocus ? ink.ring : ink.separatorStrong).cgColor
        paintContent()
    }

    /// The subclass's texts and glyphs, in ``ink``.
    func paintContent() {}

    /// Presses in while held and comes back on release, about its centre; under Reduce Motion it does not move.
    private func press() {
        guard let layer = body.layer else { return }
        let size = body.bounds.size
        var transform = CATransform3DIdentity
        if isPressed {
            transform = CATransform3DMakeTranslation(size.width / 2, size.height / 2, 0)
            transform = CATransform3DScale(transform, pressed, pressed, 1)
            transform = CATransform3DTranslate(transform, -size.width / 2, -size.height / 2, 0)
        }
        Motion.home.set(layer, "transform", to: NSValue(caTransform3D: transform), movementFade: .hover)
    }

    override func layout() {
        super.layout()
        if !isPressed { body.frame = bounds }
        glass.frame = body.bounds
        solid.frame = body.bounds
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        paint()
    }

    // MARK: Pointer and keys

    /// The control takes its own clicks: nothing inside it is a control.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, let superview, bounds.contains(convert(point, from: superview)) else { return nil }
        return self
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
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick() }
    }

    override func viewDidHide() {
        super.viewDidHide()
        isHovered = false
        isPressed = false
    }

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    /// No system focus ring: the keyboard's place shows as the control's own fill.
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
        guard !isHiddenOrHasHiddenAncestor else { return super.keyDown(with: event) }
        // A key on it shows where the keyboard is, also after a click put it there.
        showsFocus = true
        if keys.contains(event.keyCode) {
            if !event.isARepeat { onClick() }
        } else if !onKey(event) {
            super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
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
