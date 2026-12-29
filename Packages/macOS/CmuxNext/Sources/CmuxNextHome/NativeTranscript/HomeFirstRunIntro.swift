import AppKit
import CmuxNextDesign

/// The Chief's first-open message at the top of the empty Chief conversation (`HomeFirstRunView`):
/// a Chief bubble with the fixed intro text. It rises and fades in once when it is shown, on the
/// Home motion gate (Reduce Motion skips the rise). `ChiefIntroStore` decides whether it shows.
final class HomeFirstRunIntro: NSView {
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

    private struct ColorsKey: Equatable {
        let text: ColorKey
        let fill: ColorKey
    }

    private struct MeasuredHeight {
        let text: String
        let font: NSFont?
        let width: CGFloat
        let height: CGFloat
    }

    private struct LayoutKey: Equatable {
        let bounds: CGRect
        let scale: CGFloat
    }

    let label = ChromeLabel(wrappingLabelWithString: "")
    private var scale: CGFloat = 1
    private var appliedColorsKey: ColorsKey?
    private var cachedHeight: MeasuredHeight?
    private var appliedLayoutKey: LayoutKey?
    var measureWrappedHeight: @MainActor (ChromeLabel, CGFloat) -> CGFloat = { ceil($0.size(forWidth: $1).height) }
    var onApplyColors: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?

    static let padding: CGFloat = 12
    static var cornerRadius: CGFloat { Metrics.surfaceCornerRadius }
    /// How far the bubble rises into place, in points before the interface scale.
    static let rise: CGFloat = 8

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Self.cornerRadius
        label.font = .systemFont(ofSize: TypeScale.Base.detail)
        label.alignment = .left
        label.maximumNumberOfLines = 0
        label.isSelectable = false
        label.setAccessibilityRole(.staticText)
        addSubview(label)
        // The text is the element VoiceOver reads; the bubble itself adds nothing (as the hero does).
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// Sets the intro text.
    func setText(_ text: String) {
        guard label.stringValue != text else { return }
        label.stringValue = text
        cachedHeight = nil
        needsLayout = true
    }

    func applyScale(_ scale: CGFloat) {
        guard self.scale != scale else { return }
        self.scale = scale
        label.font = .systemFont(ofSize: TypeScale.Base.detail * scale)
        cachedHeight = nil
        appliedLayoutKey = nil
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    func applyColors(text: NSColor, fill: NSColor) { // theme-scoped
        let key: ColorsKey?
        if let textKey = ColorKey(text), let fillKey = ColorKey(fill) {
            key = ColorsKey(text: textKey, fill: fillKey)
        } else {
            key = nil
        }
        if let key, appliedColorsKey == key { return }
        label.textColor = text
        layer?.backgroundColor = fill.cgColor
        appliedColorsKey = key
        onApplyColors?()
    }

    /// The bubble's height in a column `width` wide: the wrapped text and its padding.
    func height(for width: CGFloat) -> CGFloat {
        let inner = max(0, width - 2 * Self.padding * scale)
        let text = label.stringValue
        let font = label.font
        let textHeight: CGFloat
        if let cached = cachedHeight, cached.text == text, cached.font == font, cached.width == inner {
            textHeight = cached.height
        } else {
            textHeight = measureWrappedHeight(label, inner)
            cachedHeight = MeasuredHeight(text: text, font: font, width: inner, height: textHeight)
        }
        return textHeight + 2 * Self.padding * scale
    }

    /// Plays the one-time entrance: the bubble rises and fades in. The gate sets the duration, skips
    /// the rise under Reduce Motion, and shows the bubble in place when animation is off.
    func animateIn() {
        guard let layer else { return }
        Motion.home.set(layer, "transform.translation.y", to: CGFloat(0), movementFade: .fadeIn, from: Self.rise * scale)
        Motion.home.set(layer, "opacity", to: Float(1), fade: .fadeIn, from: Float(0))
    }

    override func layout() {
        super.layout()
        let key = LayoutKey(bounds: bounds, scale: scale)
        if appliedLayoutKey == key { return }
        let frame = bounds.insetBy(dx: Self.padding * scale, dy: Self.padding * scale)
        if label.frame != frame { label.frame = frame }
        appliedLayoutKey = key
        onLayoutPass?()
    }
}
