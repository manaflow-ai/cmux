import AppKit
import CmuxNextDesign

/// The first thing Chief offers on a Mac with no coding agent connected: start on Particle-1 now, with no account
/// and no install. One wide Liquid Glass capsule, the model pill's larger sibling: Particle-1's mark, "Start free with
/// Particle-1" over "Free · Non-ZDR, shared for training", and an arrow in the accent's disc at its end, concentric
/// with the capsule. The whole capsule is the button (click, Return or Space); keyboard focus is its own veil.
final class HomeChiefParticleOption: NSView {
    private let glass = GlassPanelView(style: .regular, cornerRadius: 26, interactive: true)
    private let solid = NSView()
    private let mark = NSImageView()
    private let title = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.startParticle)
    private let detail = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.particleSubtitle)
    private let disc = NSView()
    private let arrow = NSImageView()
    private var scale: CGFloat = 1
    private var ink = HomeChiefOnboardingInk.dark
    private var accent = NSColor.clear
    private var onAccent = NSColor.clear
    private var isHovered = false { didSet { if isHovered != oldValue { paint() } } }
    private var isPressed = false { didSet { if isPressed != oldValue { paint() } } }
    private var isFocused = false { didSet { if isFocused != oldValue { paint() } } }
    var onClick: () -> Void = {}

    static let height: CGFloat = 52
    private static let padLeading: CGFloat = 16
    private static let markSide: CGFloat = 20
    private static let gap: CGFloat = 11
    /// The disc sits 14 points in from the capsule's end: its radius (12) is the capsule's (26) less that.
    private static let discSide: CGFloat = 24
    private static let discInset: CGFloat = 14

    override init(frame: NSRect) {
        super.init(frame: frame)
        ReduceTransparency.shared.register(following: self)
        wantsLayer = true
        focusRingType = .none
        solid.wantsLayer = true
        addSubview(solid)
        addSubview(glass)
        mark.imageScaling = .scaleProportionallyDown
        for label in [title, detail] {
            label.isSelectable = false
            label.lineBreakMode = .byTruncatingTail
            label.setAccessibilityElement(false)
        }
        disc.wantsLayer = true
        arrow.imageScaling = .scaleProportionallyUpOrDown
        for view in [mark, title, detail, disc, arrow] as [NSView] { addSubview(view) }
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(HomeChiefOnboardingStrings.startParticle)
        setAccessibilityHelp(HomeChiefOnboardingStrings.particleSubtitle)
        applyScale(1)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    var height: CGFloat { Self.height * scale }

    func applyScale(_ scale: CGFloat) {
        self.scale = scale
        title.font = .systemFont(ofSize: TypeScale.Base.body * scale, weight: TypeScale.emphasis)
        detail.font = .systemFont(ofSize: TypeScale.Base.caption * scale)
        arrow.image = NSImage(systemSymbolName: "arrow.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11 * scale, weight: .semibold))
        glass.cornerRadius = Self.height * scale / 2
        solid.layer?.cornerRadius = Self.height * scale / 2 // radius-allow: a capsule
        disc.layer?.cornerRadius = Self.discSide * scale / 2 // radius-allow: a disc, concentric with the capsule's end
        applyMark()
        needsLayout = true
    }

    /// The card's inks, and the chat's accent with the ink on it for the arrow's disc.
    func applyInk(_ ink: HomeChiefOnboardingInk, accent: NSColor, onAccent: NSColor) { // theme-scoped
        self.ink = ink
        self.accent = accent
        self.onAccent = onAccent
        applyMark()
        paint()
    }

    private func applyMark() {
        mark.image = HomeChiefHarnessMark.image(for: HomeChiefOnboardingEngine.particle, side: Self.markSide * scale, dark: ink.isDark)
        mark.contentTintColor = ink.text
    }

    private func paint() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let opaque = ReduceTransparency.shared.isEnabled
        glass.isHidden = opaque
        solid.isHidden = !opaque && !isHovered && !isPressed && !isFocused
        solid.layer?.backgroundColor = (opaque ? (isPressed ? ink.insetStrong : ink.raised) : isPressed ? ink.selection : ink.hover).cgColor
        solid.layer?.borderColor = ink.separatorStrong.cgColor
        solid.layer?.borderWidth = opaque ? 1 / max(1, window?.backingScaleFactor ?? 2) : 0
        title.textColor = ink.text
        detail.textColor = ink.secondary
        disc.layer?.backgroundColor = accent.cgColor
        arrow.contentTintColor = onAccent
    }

    override func layout() {
        super.layout()
        glass.frame = bounds
        solid.frame = bounds
        let mid = bounds.height / 2, s = scale
        let side = Self.discSide * s
        disc.frame = CGRect(x: bounds.width - Self.discInset * s - side, y: (mid - side / 2).rounded(), width: side, height: side)
        let glyph = 13 * s
        arrow.frame = CGRect(x: (disc.frame.midX - glyph / 2).rounded(), y: (disc.frame.midY - glyph / 2).rounded(), width: glyph, height: glyph)
        let x = Self.padLeading * s, markSide = Self.markSide * s
        mark.frame = CGRect(x: x, y: (mid - markSide / 2).rounded(), width: markSide, height: markSide)
        let textX = x + markSide + Self.gap * s
        let room = max(0, disc.frame.minX - Self.gap * s - textX)
        let titleSize = title.naturalSize, detailSize = detail.naturalSize
        let block = ceil(titleSize.height) + 1 + ceil(detailSize.height)
        let top = (mid - block / 2).rounded()
        title.frame = CGRect(x: textX, y: top, width: min(ceil(titleSize.width), room), height: ceil(titleSize.height))
        detail.frame = CGRect(x: textX, y: title.frame.maxY + 1, width: min(ceil(detailSize.width), room), height: ceil(detailSize.height))
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        paint()
    }

    // MARK: Pointer and keys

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
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick() }
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }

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
        if [36, 76, 49].contains(event.keyCode), !event.isARepeat { onClick() } else { super.keyDown(with: event) }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick()
        return true
    }
}

extension HomeChiefParticleOption: ReduceTransparencyFollower {
    func reduceTransparencyChanged() { paint() }
}
