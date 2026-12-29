import AppKit
import CmuxNextDesign

/// The lab's macOS switch (`.mac-switch`): 32 by 19 points, a 15 point knob 2 points in, green when on. A click,
/// Space or Return while it has keyboard focus, or VoiceOver's press flips it and reports the new value.
final class HomeChiefOnboardingSwitch: NSView {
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

    private struct AppliedColorKey: Equatable {
        let on: ColorKey
        let off: ColorKey
    }

    private struct KnobLayoutKey: Equatable {
        let width: CGFloat
        let scale: CGFloat
        let isOn: Bool
    }

    private let knob = CALayer()
    private var scale: CGFloat = 1
    private var colors: (on: NSColor, off: NSColor) = (.systemGreen, .tertiaryLabelColor)
    private var appliedColorKey: AppliedColorKey?
    private var appliedBackgroundKey: ColorKey?
    private var appliedKnobLayoutKey: KnobLayoutKey?
    private(set) var cachedKnobShadowSide: CGFloat?
    var onApplyColors: (@MainActor () -> Void)?
    var onKnobLayout: (@MainActor () -> Void)?
    var onToggle: (Bool) -> Void = { _ in }
    var isOn = false { didSet { if isOn != oldValue { paint(animated: window != nil); setAccessibilityValue(isOn) } } }

    static let size = CGSize(width: 32, height: 19)
    static let knobSide: CGFloat = 15
    static let knobInset: CGFloat = 2

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        knob.backgroundColor = NSColor.white.cgColor
        knob.shadowColor = NSColor.black.cgColor
        knob.shadowOpacity = 0.25
        knob.shadowRadius = 1
        knob.shadowOffset = CGSize(width: 0, height: -1)
        layer?.addSublayer(knob)
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        setAccessibilitySubrole(.switch)
        setAccessibilityValue(false)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    func applyScale(_ scale: CGFloat) {
        guard self.scale != scale else { return }
        self.scale = scale
        appliedKnobLayoutKey = nil
        needsLayout = true
    }

    func applyColors(on: NSColor, off: NSColor) { // theme-scoped
        let key: AppliedColorKey?
        if let onKey = ColorKey(on), let offKey = ColorKey(off) {
            key = AppliedColorKey(on: onKey, off: offKey)
        } else {
            key = nil
        }
        if let key, appliedColorKey == key { return }
        colors = (on, off)
        appliedColorKey = key
        paint(animated: false)
        onApplyColors?()
    }

    override var intrinsicContentSize: NSSize { NSSize(width: Self.size.width * scale, height: Self.size.height * scale) }

    private func paint(animated: Bool) {
        let nextColor = isOn ? colors.on : colors.off
        let nextBgKey = ColorKey(nextColor)
        let knobKey = KnobLayoutKey(width: bounds.width, scale: scale, isOn: isOn)
        let bgUnchanged = nextBgKey != nil && appliedBackgroundKey == nextBgKey
        let knobUnchanged = appliedKnobLayoutKey == knobKey
        if bgUnchanged, knobUnchanged { return }
        Motion.home.transaction(animated ? .hover : nil) {
            if !bgUnchanged {
                layer?.backgroundColor = nextColor.cgColor
                appliedBackgroundKey = nextBgKey
            }
            layoutKnob()
        }
    }

    private func layoutKnob() {
        let key = KnobLayoutKey(width: bounds.width, scale: scale, isOn: isOn)
        if appliedKnobLayoutKey == key { return }
        let side = Self.knobSide * scale, inset = Self.knobInset * scale
        let nextFrame = CGRect(x: isOn ? bounds.width - inset - side : inset, y: inset, width: side, height: side)
        if knob.frame != nextFrame { knob.frame = nextFrame }
        let radius = side / 2
        if knob.cornerRadius != radius { knob.cornerRadius = radius }
        if side <= 0 {
            knob.shadowPath = nil
            cachedKnobShadowSide = nil
        } else if cachedKnobShadowSide != side || knob.shadowPath == nil {
            cachedKnobShadowSide = side
            knob.shadowPath = CGPath(roundedRect: CGRect(origin: .zero, size: CGSize(width: side, height: side)),
                                     cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        appliedKnobLayoutKey = key
        onKnobLayout?()
    }

    override func layout() {
        super.layout()
        let cornerRadius = bounds.height / 2
        if layer?.cornerRadius != cornerRadius { layer?.cornerRadius = cornerRadius }
        let key = KnobLayoutKey(width: bounds.width, scale: scale, isOn: isOn)
        guard appliedKnobLayoutKey != key else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutKnob()
        CATransaction.commit()
    }

    private func flip() {
        isOn.toggle()
        onToggle(isOn)
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { flip() }
    }

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        guard bounds.width > 0, bounds.height > 0, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let radius = max(0, min(bounds.height / 2, min(bounds.width, bounds.height) / 2))
        if radius > 0 {
            ctx.addPath(CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.fillPath()
        } else {
            ctx.fill(bounds)
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 49, 76: if !event.isARepeat { flip() } // Return, Space, keypad Enter
        default: super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        flip()
        return true
    }
}
