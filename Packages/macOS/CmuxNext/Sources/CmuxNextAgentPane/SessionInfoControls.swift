import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// A running row's three-dot wave. The page supplies the index and cadence; Motion only gates
/// whether the supplied loop may run, and Core Animation owns the repeating work.
final class SessionInfoWaveView: NSView {
    private let dots = CAReplicatorLayer()
    private let dot = CAShapeLayer()
    private var wave: AgentPaneSessionInfoModel.Wave
    private let color: CGColor
    private var motionSubscription: MotionSubscription?
    /// Says when the wave may have come into sight or left it (moved to a window, shown, its
    /// window's occlusion changed). It owns the window observation, so this view has no `deinit`.
    private let visibility = AgentPaneVisibilityProbe(frame: .zero)

    init(wave: AgentPaneSessionInfoModel.Wave, color: NSColor) {
        self.wave = wave
        self.color = color.cgColor
        super.init(frame: .zero)
        wantsLayer = true
        dots.actions = [:]
        dot.actions = [:]
        dots.addSublayer(dot)
        layer?.addSublayer(dots)
        visibility.onChange = { [weak self] in self?.updateAnimation() }
        addSubview(visibility)
        motionSubscription = Motion.changes.subscribe { [weak self] _ in self?.updateAnimation() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        dots.frame = bounds
        dots.instanceCount = 3
        let dotSize: CGFloat = 3
        let gap: CGFloat = 2.5
        dot.frame = CGRect(x: 0, y: (bounds.height - dotSize) / 2, width: dotSize, height: dotSize)
        dot.path = CGPath(ellipseIn: dot.bounds, transform: nil)
        dot.fillColor = color
        dots.instanceTransform = CATransform3DMakeTranslation(dotSize + gap, 0, 0)
        updateAnimation()
    }

    func update(wave: AgentPaneSessionInfoModel.Wave, color: NSColor) {
        self.wave = wave
        dot.fillColor = color.cgColor
        updateAnimation()
    }

    private func updateAnimation() {
        guard let dot = dots.sublayers?.first as? CAShapeLayer else { return }
        dot.removeAllAnimations()
        guard window != nil, !isHiddenOrHasHiddenAncestor, window?.occlusionState.contains(.visible) != false,
              Motion.indicators.animatesLoops else {
            dot.opacity = 1
            return
        }
        let period = max(0.001, Double(wave.periodMs) / 1000)
        let step = max(0, Double(wave.stepMs) / 1000)
        let animation = Motion.sampledKeyframes("opacity", values: [0.55, 0.775, 1, 0.775, 0.55, 0.55, 0.55, 0.55, 0.55, 0.55, 0.55], duration: period)
        animation.repeatCount = .infinity
        animation.beginTime = dot.convertTime(SpinnerClock().beginTime(cycle: period) - Double(wave.index) * step, from: nil)
        dots.instanceDelay = step
        dot.add(animation, forKey: "session-info.wave")
    }
}

/// A section's six-dot drag grip, drawn here as the web panel draws its handle (SessionInfoSection.tsx
/// `GRIP_DOTS`: a 6 by 14 box, dots of radius 0.9 at x 1.25 and 4.75, y 3, 7 and 11). Muted at rest,
/// the text color while it drags.
final class SessionInfoGripView: NSView {
    static let size = CGSize(width: 6, height: 14)
    private let rest: NSColor
    private let litColor: NSColor
    var lit = false { didSet { if lit != oldValue { needsDisplay = true } } }

    init(rest: NSColor, lit: NSColor) {
        self.rest = rest
        self.litColor = lit
        super.init(frame: CGRect(origin: .zero, size: Self.size))
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    /// The grip only draws: a press or drag on its dots goes to its line, which owns the grip's box
    /// (``SessionInfoLineView/gripHitRect``) and starts the reorder.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        (lit ? litColor : rest).setFill()
        let radius: CGFloat = 0.9
        for y in [3, 7, 11] as [CGFloat] {
            for x in [1.25, 4.75] as [CGFloat] {
                NSBezierPath(ovalIn: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius)).fill()
            }
        }
    }
}

/// A button at a line's trailing edge: a symbol or a short label, lit on its own hover.
final class SessionInfoButtonView: NSView {
    let button: AgentPaneSessionInfoModel.Button
    private let ink: SessionInfoInk
    private let content: NSView
    private var hovered = false { didSet { paint() } }
    var onPress: (() -> Void)?
    private var enabled: Bool { button.disabled != true }

    init(button: AgentPaneSessionInfoModel.Button, ink: SessionInfoInk) {
        self.button = button
        self.ink = ink
        let tint = button.disabled == true ? ink.colors.tertiary : ink.colors.secondary
        if let symbol = button.symbol {
            let image = NSImageView()
            image.image = NSImage(systemSymbolName: symbol, accessibilityDescription: button.label)?
                .withSymbolConfiguration(.init(pointSize: Typography.caption.pointSize, weight: .regular))
            image.contentTintColor = tint
            content = image
        } else {
            let label = ChromeLabel(labelWithString: button.label)
            label.font = Typography.caption
            label.textColor = tint
            content = label
        }
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = Metrics.buttonCornerRadius
        addSubview(content)
        themedToolTip = button.label
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(button.label)
        setAccessibilityEnabled(enabled)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    var naturalWidth: CGFloat {
        let inner = (content as? ChromeLabel)?.naturalSize.width ?? 12
        return max(18, inner + 10)
    }

    override func layout() {
        super.layout()
        let size = (content as? ChromeLabel)?.naturalSize ?? CGSize(width: 12, height: 12)
        content.frame = CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { focusEnclosingSessionInfoPanel() }
    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        press()
    }

    override func accessibilityPerformPress() -> Bool { press() }

    // Keyboard: with Full Keyboard Access an enabled button is a key view; Space or Return presses it.
    override var acceptsFirstResponder: Bool { enabled }
    override var canBecomeKeyView: Bool { enabled && NSApp.isFullKeyboardAccessEnabled }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: Metrics.buttonCornerRadius, yRadius: Metrics.buttonCornerRadius).fill() }
    override func keyDown(with event: NSEvent) {
        if SessionInfoKeys.presses(event), press() { return }
        super.keyDown(with: event)
    }

    /// Runs the button's action unless it is disabled.
    @discardableResult func press() -> Bool {
        guard enabled else { return false }
        if let onPress { onPress() } else { ink.act(button.action, ink.rect(self)) }
        return true
    }

    private func paint() {
        layer?.backgroundColor = hovered && enabled ? ink.colors.hover.cgColor : nil
    }
}
