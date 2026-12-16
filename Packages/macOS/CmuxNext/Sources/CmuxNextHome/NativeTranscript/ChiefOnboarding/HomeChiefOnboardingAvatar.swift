import AppKit
import CmuxNextDesign

/// Chief's photo on Meet Chief's customize step, as the lab's `.identity-avatar-btn`: a 42 point circle on the
/// monogram's grey gradient with the name's initials (15: the type scale's step for the lab's 16.5), which hover dims under "Edit" (black at 48 %).
/// A click opens the Chief's settings card, where the photo changes.
final class HomeChiefOnboardingAvatar: NSView {
    private let gradient = CAGradientLayer()
    private let initials = ChromeLabel(labelWithString: "")
    private let veil = CALayer()
    private let edit = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.editPhoto)
    private var scale: CGFloat = 1
    private var isHovered = false { didSet { if isHovered != oldValue { paintHover() } } }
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

    /// The initials of `name` (up to two letters), as the lab's monogram.
    func show(name: String) {
        let words = name.split(whereSeparator: \.isWhitespace)
        let letters = words.count > 1 ? words.prefix(2).compactMap(\.first).map(String.init).joined() : String(name.prefix(2))
        initials.stringValue = letters.uppercased()
        needsLayout = true
    }

    func applyScale(_ scale: CGFloat) {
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

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.width / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = bounds
        veil.frame = bounds
        CATransaction.commit()
        for label in [initials, edit] {
            let h = ceil(label.intrinsicContentSize.height)
            label.frame = CGRect(x: 0, y: (bounds.height - h) / 2, width: bounds.width, height: h)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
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
