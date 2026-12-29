import AppKit
import CmuxNextDesign
import MessagesLabHome

/// Chief's photo on Meet Chief's customize step, as the lab's `.identity-avatar-btn`: a 42 point circle on the
/// monogram's grey gradient with the name's initials (15: the type scale's step for the lab's 16.5), which hover dims under "Edit" (black at 48 %).
/// A click opens the Chief's settings card, where the photo changes.
final class HomeChiefOnboardingAvatar: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct AppliedInkKey: Equatable {
        let top: ColorKey
        let bottom: ColorKey
    }

    private struct LayoutKey: Equatable {
        let size: CGSize
        let initialsHeight: CGFloat
        let editHeight: CGFloat
    }

    struct LabelHeightsKey: Equatable {
        let initialsText: String
        let scale: CGFloat
        let backingScale: CGFloat
    }

    private let gradient = CAGradientLayer()
    private let initials = ChromeLabel(labelWithString: "")
    private let veil = CALayer()
    private let edit = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.editPhoto)
    private var scale: CGFloat = 1
    private var appliedScale: CGFloat?
    private(set) var cachedLabelHeights: (key: LabelHeightsKey, initials: CGFloat, edit: CGFloat)?
    private var isHovered = false { didSet { if isHovered != oldValue { paintHover() } } }
    private var tracking: NSTrackingArea?
    private var appliedName: String?
    private var appliedInkKey: AppliedInkKey?
    private var appliedLayoutKey: LayoutKey?
    var measureLabelHeight: @MainActor (ChromeLabel) -> CGFloat = { ceil($0.intrinsicContentSize.height) }
    var onShowWrite: (@MainActor () -> Void)?
    var onApplyScale: (@MainActor () -> Void)?
    var onApplyInk: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?
    var onClick: () -> Void = {}

    static let side: CGFloat = 42

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        gradient.actions = ["bounds": NSNull(), "position": NSNull(), "colors": NSNull(), "locations": NSNull()]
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
        guard appliedName != name else { return }
        appliedName = name
        let next = MonogramAvatar(name: String(name.prefix(64))).initials
        if initials.stringValue != next {
            initials.stringValue = next
            cachedLabelHeights = nil
            appliedLayoutKey = nil
        }
        onShowWrite?()
        needsLayout = true
    }

    func applyScale(_ scale: CGFloat) {
        guard appliedScale != scale else { return }
        appliedScale = scale
        self.scale = scale
        initials.font = .systemFont(ofSize: TypeScale.Base.title * scale)
        edit.font = .systemFont(ofSize: TypeScale.Base.caption * scale, weight: TypeScale.emphasis)
        cachedLabelHeights = nil
        appliedLayoutKey = nil
        onApplyScale?()
        needsLayout = true
    }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        let key: AppliedInkKey?
        if let topKey = ColorKey(ink.monogramTop), let bottomKey = ColorKey(ink.monogramBottom) {
            key = AppliedInkKey(top: topKey, bottom: bottomKey)
        } else {
            key = nil
        }
        if let key, appliedInkKey == key { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.colors = [ink.monogramTop.cgColor, ink.monogramBottom.cgColor]
        CATransaction.commit()
        appliedInkKey = key
        onApplyInk?()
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
        let labelKey = LabelHeightsKey(initialsText: initials.stringValue, scale: scale, backingScale: window?.backingScaleFactor ?? 2)
        let initialsHeight: CGFloat
        let editHeight: CGFloat
        if let cached = cachedLabelHeights, cached.key == labelKey {
            initialsHeight = cached.initials
            editHeight = cached.edit
        } else {
            initialsHeight = measureLabelHeight(initials)
            editHeight = measureLabelHeight(edit)
            cachedLabelHeights = (labelKey, initialsHeight, editHeight)
        }
        let key = LayoutKey(size: bounds.size, initialsHeight: initialsHeight, editHeight: editHeight)
        if appliedLayoutKey == key { return }
        let radius = bounds.width / 2
        if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if gradient.frame != bounds { gradient.frame = bounds }
        if veil.frame != bounds { veil.frame = bounds }
        CATransaction.commit()
        let initialsFrame = CGRect(x: 0, y: (bounds.height - initialsHeight) / 2, width: bounds.width, height: initialsHeight)
        if initials.frame != initialsFrame { initials.frame = initialsFrame }
        let editFrame = CGRect(x: 0, y: (bounds.height - editHeight) / 2, width: bounds.width, height: editHeight)
        if edit.frame != editFrame { edit.frame = editFrame }
        appliedLayoutKey = key
        onLayoutPass?()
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
