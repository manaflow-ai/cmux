import AppKit
import CmuxNextDesign
import MessagesLabHome

/// Chief's photo on Meet Chief's customize step, as the lab's `.identity-avatar-btn`: a 42 point circle on the
/// monogram's grey gradient with the name's initials (15: the type scale's step for the lab's 16.5), which hover dims under "Edit" (black at 48 %).
/// A click opens the Chief's settings card, where the photo changes.
final class HomeChiefOnboardingAvatar: NSView {
    private let gradient = CAGradientLayer()
    private let initials = ChromeLabel(labelWithString: "")
    private let veil = CALayer()
    private let edit = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.editPhoto)
    private var scale: CGFloat = 1
    private var appliedScale: CGFloat?
    struct LabelHeightsKey: Equatable {
        let initialsText: String
        let scale: CGFloat
        let backingScale: CGFloat
    }
    private(set) var cachedLabelHeights: (key: LabelHeightsKey, initials: CGFloat, edit: CGFloat)?
    private var lastLayerBounds: CGRect?
    private var isHovered = false { didSet { if isHovered != oldValue { paintHover() } } }
    private var tracking: NSTrackingArea?
    var onClick: () -> Void = {}

    static let side: CGFloat = 42

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(gradient)
        // colour-allow: the photo's edit veil, a black scrim as Messages' contact photo draws it, in both themes.
        veil.backgroundColor = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.48).cgColor
        for label in [initials, edit] {
            label.isSelectable = false
            label.alignment = .center
            label.textColor = .white
            label.setAccessibilityElement(false)
            addSubview(label)
        }
        layer?.addSublayer(veil)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(HomeChiefOnboardingStrings.photo)
        paintHover()
        applyScale(1)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// The initials of `name` (up to two letters), reusing `MessagesLabHome`'s ``MonogramAvatar``.
    func show(name: String) {
        initials.stringValue = MonogramAvatar(name: String(name.prefix(64))).initials
        needsLayout = true
    }

    func applyScale(_ scale: CGFloat) {
        guard appliedScale != scale else { return }
        appliedScale = scale
        self.scale = scale
        initials.font = .systemFont(ofSize: TypeScale.Base.title * scale)
        edit.font = .systemFont(ofSize: TypeScale.Base.caption * scale, weight: TypeScale.emphasis)
        needsLayout = true
    }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        gradient.colors = [ink.monogramTop.cgColor, ink.monogramBottom.cgColor]
    }

    private func paintHover() {
        Motion.home.transaction(.hover) {
            veil.opacity = isHovered ? 1 : 0
            initials.alphaValue = isHovered ? 0.14 : 1
            edit.alphaValue = isHovered ? 1 : 0
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        if lastLayerBounds != bounds {
            layer?.cornerRadius = bounds.width / 2
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            gradient.frame = bounds
            veil.frame = bounds
            CATransaction.commit()
            lastLayerBounds = bounds
        }
        let key = LabelHeightsKey(initialsText: initials.stringValue, scale: scale, backingScale: window?.backingScaleFactor ?? 2)
        let heights: (initials: CGFloat, edit: CGFloat)
        if let cached = cachedLabelHeights, cached.key == key {
            heights = (cached.initials, cached.edit)
        } else {
            let ih = ceil(initials.intrinsicContentSize.height)
            let eh = ceil(edit.intrinsicContentSize.height)
            cachedLabelHeights = (key, ih, eh)
            heights = (ih, eh)
        }
        initials.frame = CGRect(x: 0, y: (bounds.height - heights.initials) / 2, width: bounds.width, height: heights.initials)
        edit.frame = CGRect(x: 0, y: (bounds.height - heights.edit) / 2, width: bounds.width, height: heights.edit)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeInKeyWindow])
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick() }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick()
        return true
    }
}
