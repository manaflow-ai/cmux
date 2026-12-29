import AppKit
import CmuxNextDesign

/// An on/off switch in the theme: on, its track is the theme's focus color
/// (never the system blue); the size of the system's switch.
@MainActor
final class MacScreenSwitch: NSControl, MacScreenInked {
    private struct ColorKey: Equatable {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat

        init(_ color: NSColor) {
            let srgb = color.usingColorSpace(.sRGB) ?? color
            r = srgb.redComponent
            g = srgb.greenComponent
            b = srgb.blueComponent
            a = srgb.alphaComponent
        }
    }

    private struct StateKey: Equatable {
        let size: CGSize
        let isOn: Bool
        let isEnabled: Bool
        let isDark: Bool
        let focus: ColorKey
        let primary: ColorKey
        let separator: ColorKey
    }

    var isOn = false {
        didSet {
            guard isOn != oldValue else { return }
            setAccessibilityValue(isOn ? 1 : 0)
            refresh(animated: window != nil)
        }
    }
    var onChange: (Bool) -> Void = { _ in }
    private let track = CALayer()
    private let knob = CALayer()
    private var knobShadowCache = ShadowPathCache()
    private var colors = MacScreenColors()
    private var appliedStateKey: StateKey?
    var stateApplyCount = 0
    private static let size = NSSwitch().intrinsicContentSize

    init(id: String, label: String) {
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.addSublayer(track)
        layer?.addSublayer(knob)
        knob.shadowOpacity = 0.25
        knob.shadowRadius = 1
        knob.shadowOffset = CGSize(width: 0, height: -0.5)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        setAccessibilitySubrole(.switch)
        setAccessibilityLabel(label)
        setAccessibilityValue(0)
        setAccessibilityIdentifier(id)
        refresh(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize { Self.size }
    override var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            refresh(animated: false)
        }
    }
    override var acceptsFirstResponder: Bool { isEnabled && NSApp.isFullKeyboardAccessEnabled }
    override var canBecomeKeyView: Bool { acceptsFirstResponder }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func apply(_ colors: MacScreenColors) {
        guard self.colors != colors else { return }
        self.colors = colors
        refresh(animated: false)
    }

    override func layout() {
        super.layout()
        refresh(animated: false)
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        flip()
    }

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " {
            if isEnabled { flip() }
        } else {
            super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        flip()
        return true
    }

    private func flip() {
        isOn.toggle()
        onChange(isOn)
    }

    private func currentStateKey() -> StateKey {
        let size = bounds.size == .zero ? Self.size : bounds.size
        return StateKey(
            size: size,
            isOn: isOn,
            isEnabled: isEnabled,
            isDark: colors.isDark,
            focus: ColorKey(colors.focus),
            primary: ColorKey(colors.primary),
            separator: ColorKey(colors.separator)
        )
    }

    private func refresh(animated: Bool) {
        let key = currentStateKey()
        guard appliedStateKey != key else { return }
        appliedStateKey = key
        stateApplyCount += 1
        guard animated else { return Motion.feedback.transaction(nil) { applyState(size: key.size) } }
        Motion.feedback.transaction(spring: .selection, in: window) { applyState(size: key.size) }
    }

    private func applyState(size: CGSize) {
        let trackFrame = CGRect(origin: .zero, size: size)
        if track.frame != trackFrame { track.frame = trackFrame }
        let trackRadius = size.height / 2
        if track.cornerRadius != trackRadius { track.cornerRadius = trackRadius } // radius-allow: the system switch's capsule track, not a button face
        let inset: CGFloat = 2
        // The system switch's knob: a capsule 1.6 times as wide as it is tall (32 × 20 in a 54 × 24 track).
        let knobHeight = size.height - inset * 2
        let knobWidth = min(size.width - inset * 2, (knobHeight * 1.6).rounded())
        let knobFrame = CGRect(x: isOn ? size.width - inset - knobWidth : inset, y: inset, width: knobWidth, height: knobHeight)
        if knob.frame != knobFrame { knob.frame = knobFrame }
        let knobRadius = knobHeight / 2
        if knob.cornerRadius != knobRadius { knob.cornerRadius = knobRadius } // radius-allow: the switch knob, a capsule
        knobShadowCache.update(layer: knob, active: knobWidth > 0 && knobHeight > 0, rect: CGRect(origin: .zero, size: CGSize(width: knobWidth, height: knobHeight)), cornerRadius: knobRadius)
        // Off, the system switch's track is the ink at 10% (light gray on light, a lift on dark) and its knob is
        // a light gray in dark mode; on, the track is the theme's focus color.
        track.backgroundColor = (isOn ? colors.focus : colors.primary.withAlphaComponent(0.1)).cgColor
        let borderWidth: CGFloat = isOn ? 0 : 0.5
        if track.borderWidth != borderWidth { track.borderWidth = borderWidth }
        track.borderColor = colors.separator.cgColor
        knob.backgroundColor = (colors.isDark && !isOn ? NSColor(white: 0.886, alpha: 1) : NSColor.white).cgColor
        let targetAlpha: CGFloat = isEnabled ? 1 : 0.45
        if alphaValue != targetAlpha { alphaValue = targetAlpha }
    }
}
