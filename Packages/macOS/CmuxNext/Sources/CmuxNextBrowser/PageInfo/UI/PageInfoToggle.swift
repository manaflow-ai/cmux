import AppKit
import CmuxNextDesign
import QuartzCore

/// The permission toggle, in ink: the track is the foreground when on (no accent color; the one
/// saturated hue is driver state's) and a faint fill when off, the knob flat (no painted shadow
/// or sheen), sized for a 28 menu row.
final class PageInfoToggle: NSView {
    var onChange: ((Bool) -> Void)?

    var isOn = false {
        didSet {
            guard oldValue != isOn else { return }
            refresh(animated: window != nil)
            setAccessibilityValue(isOn ? 1 : 0)
        }
    }

    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        @MainActor
        init?(_ color: NSColor, in appearance: NSAppearance) {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.extendedSRGB)
            }
            guard let resolved else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct StateKey: Equatable {
        let size: CGSize
        let isOn: Bool
        let trackColor: ColorKey
        let knobColor: ColorKey
        let scale: CGFloat
    }

    private let track = CALayer()
    private let knob = CALayer()
    private var appliedStateKey: StateKey?
    var onApplyState: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(track)
        layer?.addSublayer(knob)
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        setAccessibilitySubrole(.switch)
        setAccessibilityValue(0)
        translatesAutoresizingMaskIntoConstraints = false
        refresh(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize { PageInfoStyle.toggleSize }

    override func layout() {
        super.layout()
        refresh(animated: false)
    }

    private func refresh(animated: Bool) {
        // The knob slides with the selection token (instant under Reduce
        // Motion or when animations are off).
        guard animated else { return Motion.overlays.transaction(nil) { applyState() } }
        Motion.overlays.transaction(spring: .selection, in: window) { applyState() }
    }

    private func applyState() {
        let size = bounds.size == .zero ? PageInfoStyle.toggleSize : bounds.size
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let trackColor = isOn ? PageInfoStyle.text : PageInfoStyle.pressed
            let knobColor = isOn ? PageInfoStyle.background : PageInfoStyle.secondaryText
            let key: StateKey?
            if let tKey = ColorKey(trackColor, in: effectiveAppearance),
               let kKey = ColorKey(knobColor, in: effectiveAppearance) {
                key = StateKey(size: size, isOn: isOn, trackColor: tKey, knobColor: kKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedStateKey == key { return }
            track.frame = CGRect(origin: .zero, size: size)
            track.cornerRadius = size.height / 2
            let inset: CGFloat = 2
            let diameter = size.height - inset * 2
            knob.frame = CGRect(x: isOn ? size.width - inset - diameter : inset, y: inset, width: diameter, height: diameter)
            knob.cornerRadius = diameter / 2
            effectiveAppearance.performAsCurrentDrawingAppearance {
                track.backgroundColor = trackColor.cgColor
                knob.backgroundColor = knobColor.cgColor
            }
            appliedStateKey = key
            onApplyState?()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refresh(animated: false)
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh(animated: false)
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        flip()
    }

    func flip() {
        isOn.toggle()
        onChange?(isOn)
    }

    override func accessibilityPerformPress() -> Bool {
        flip()
        return true
    }
}
