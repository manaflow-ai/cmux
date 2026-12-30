import AppKit
import CmuxNextDesign

/// A segmented picker on Meet Chief's card, as the lab's `.cmux-track`: segments 23 points high, 2 points inside a
/// recessed track with an 8 point radius and 2 points between them; the picked one rises (``HomeChiefOnboardingButton``
/// `.segment`). Effort and the permission mode use it.
final class HomeChiefOnboardingSegments: NSView {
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
        let track: ColorKey
        let secondary: ColorKey
        let text: ColorKey
        let hover: ColorKey
        let selection: ColorKey
        let separatorStrong: ColorKey
        let raised: ColorKey
        let buttonCount: Int
    }

    private struct LayoutKey: Equatable {
        let scale: CGFloat
        let widths: [CGFloat]
        let heights: [CGFloat]
    }

    private(set) var buttons: [HomeChiefOnboardingButton] = []
    private(set) var values: [String] = []
    var onPick: (String) -> Void = { _ in }
    private var scale: CGFloat = 1
    private var ink: (HomeChiefOnboardingInk, NSColor)?
    private var appliedInkKey: AppliedInkKey?
    private var appliedLayoutKey: LayoutKey?
    var onApplyScale: (@MainActor () -> Void)?
    var onApplyInk: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?

    static let inset: CGFloat = 2
    static let radius: CGFloat = 8

    /// The value shown picked; nil picks none.
    var selected: String? {
        didSet {
            guard selected != oldValue else { return }
            for (value, button) in zip(values, buttons) {
                let on = value == selected
                if button.isOn != on { button.isOn = on }
            }
        }
    }
    /// Off: the segments are dimmed and take no click (an administrator's mode, a harness check under way).
    var isEnabled = true {
        didSet {
            guard isEnabled != oldValue else { return }
            for button in buttons where button.isEnabled != isEnabled { button.isEnabled = isEnabled }
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        // The track's radius from the start: the card scales it only when the interface scale changes from 1.
        layer?.cornerRadius = Self.radius
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// The segments' values and titles; the same list keeps its buttons.
    func setItems(_ items: [(value: String, title: String)]) {
        guard items.map(\.value) != values || items.map(\.title) != buttons.map(\.title) else { return }
        for button in buttons { button.removeFromSuperview() }
        values = items.map(\.value)
        buttons = items.map { item in
            let button = HomeChiefOnboardingButton(style: .segment, title: item.title)
            button.setAccessibilityRole(.radioButton)
            button.onClick = { [weak self] in self?.onPick(item.value) }
            button.applyScale(scale)
            button.isEnabled = isEnabled
            button.isOn = item.value == selected
            addSubview(button)
            return button
        }
        appliedInkKey = nil
        appliedLayoutKey = nil
        if let ink { applyInk(ink.0, hover: ink.1) }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    func applyScale(_ scale: CGFloat) {
        guard self.scale != scale else { return }
        self.scale = scale
        let radius = Self.radius * scale
        if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
        for button in buttons { button.applyScale(scale) }
        appliedLayoutKey = nil
        onApplyScale?()
        needsLayout = true
    }

    /// The lab's track, raised segment and texts (caller resolves them inside `performWithTheme`).
    func applyInk(_ ink: HomeChiefOnboardingInk, hover: NSColor) { // theme-scoped
        let key: AppliedInkKey?
        if let trackKey = ColorKey(ink.track),
           let secondaryKey = ColorKey(ink.secondary),
           let textKey = ColorKey(ink.text),
           let hoverKey = ColorKey(ink.hover),
           let selectionKey = ColorKey(ink.selection),
           let separatorStrongKey = ColorKey(ink.separatorStrong),
           let raisedKey = ColorKey(ink.raised) {
            key = AppliedInkKey(track: trackKey, secondary: secondaryKey, text: textKey, hover: hoverKey,
                                selection: selectionKey, separatorStrong: separatorStrongKey,
                                raised: raisedKey, buttonCount: buttons.count)
        } else {
            key = nil
        }
        if let key, appliedInkKey == key { return }
        self.ink = (ink, hover)
        layer?.backgroundColor = ink.track.cgColor
        let buttonInk = HomeChiefOnboardingButton.Ink(text: ink.secondary, hoverText: ink.text, hoverFill: ink.hover,
                                                      pressedFill: ink.selection, border: ink.separatorStrong)
        for button in buttons {
            button.applyInk(buttonInk)
            button.applySegmentOn(fill: ink.raised, text: ink.text)
        }
        appliedInkKey = key
        onApplyInk?()
    }

    var fittingWidth: CGFloat {
        buttons.reduce(2 * Self.inset * scale) { $0 + $1.fittingWidth } + CGFloat(max(0, buttons.count - 1)) * Self.inset * scale
    }

    var height: CGFloat { (HomeChiefOnboardingButton.height(.segment) + 2 * Self.inset) * scale }

    override var intrinsicContentSize: NSSize { NSSize(width: fittingWidth, height: height) }

    override func layout() {
        super.layout()
        let widths = buttons.map(\.fittingWidth)
        let heights = buttons.map(\.height)
        let key = LayoutKey(scale: scale, widths: widths, heights: heights)
        if appliedLayoutKey == key { return }
        var x = Self.inset * scale
        for (index, button) in buttons.enumerated() {
            let w = widths[index]
            let nextFrame = CGRect(x: x, y: Self.inset * scale, width: w, height: heights[index])
            if button.frame != nextFrame { button.frame = nextFrame }
            x += w + Self.inset * scale
        }
        appliedLayoutKey = key
        onLayoutPass?()
    }
}
