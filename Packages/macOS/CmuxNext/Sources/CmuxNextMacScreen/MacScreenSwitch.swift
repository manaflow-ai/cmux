import AppKit
import CmuxNextDesign

/// An on/off switch in the theme: on, its track is the theme's focus color
/// (never the system blue); the size of the system's switch.
@MainActor
final class MacScreenSwitch: NSControl, MacScreenInked {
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
    private var colors = MacScreenColors()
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
    override var isEnabled: Bool { didSet { refresh(animated: false) } }
    override var acceptsFirstResponder: Bool { isEnabled && NSApp.isFullKeyboardAccessEnabled }
    override var canBecomeKeyView: Bool { acceptsFirstResponder }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func apply(_ colors: MacScreenColors) {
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

    private func refresh(animated: Bool) {
        guard animated else { return Motion.feedback.transaction(nil) { applyState() } }
        Motion.feedback.transaction(spring: .selection, in: window) { applyState() }
    }

    private func applyState() {
        let size = bounds.size == .zero ? Self.size : bounds.size
        track.frame = CGRect(origin: .zero, size: size)
        track.cornerRadius = size.height / 2 // radius-allow: the system switch's capsule track, not a button face
        let inset: CGFloat = 2
        // The system switch's knob: a capsule 1.6 times as wide as it is tall (32 × 20 in a 54 × 24 track).
        let knobHeight = size.height - inset * 2
        let knobWidth = min(size.width - inset * 2, (knobHeight * 1.6).rounded())
        knob.frame = CGRect(x: isOn ? size.width - inset - knobWidth : inset, y: inset, width: knobWidth, height: knobHeight)
        knob.cornerRadius = knobHeight / 2 // radius-allow: the switch knob, a capsule
        let knobRadius = min(knobHeight / 2, knobWidth / 2)
        knob.shadowPath = knobWidth > 0 && knobHeight > 0
            ? CGPath(roundedRect: CGRect(origin: .zero, size: CGSize(width: knobWidth, height: knobHeight)),
                     cornerWidth: knobRadius, cornerHeight: knobRadius, transform: nil)
            : nil
        // Off, the system switch's track is the ink at 10% (light gray on light, a lift on dark) and its knob is
        // a light gray in dark mode; on, the track is the theme's focus color.
        track.backgroundColor = (isOn ? colors.focus : colors.primary.withAlphaComponent(0.1)).cgColor
        track.borderWidth = isOn ? 0 : 0.5
        track.borderColor = colors.separator.cgColor
        knob.backgroundColor = (colors.isDark && !isOn ? NSColor(white: 0.886, alpha: 1) : NSColor.white).cgColor
        alphaValue = isEnabled ? 1 : 0.45
    }
}
