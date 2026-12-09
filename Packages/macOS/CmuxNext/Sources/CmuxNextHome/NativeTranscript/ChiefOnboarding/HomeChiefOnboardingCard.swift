import AppKit
import CmuxHomeRender
import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextHomeModel
import QuartzCore

/// Meet Chief inline onboarding surface (`ChiefOnboarding`):
/// - Hosts the strictly top-pinned resting SwiftUI view (intro bubbles, status line, Clean Mac setup
///   block, and compact Liquid Glass model pill) at `y = 0` so Chief's intro & pill stay 100%
///   stationary (`0 px` upward shift).
/// - Hosts the inline 3-column Liquid Glass model picker drawer directly beneath the pill, driven by
///   a single 120Hz analytical critically damped spring (`Motion.home.spring(.appear/.disappear)`),
///   fully interruptible on rapid open/close clicks, with continuous corner clipping, subtle
///   origin-aware `0.985 -> 1.0` scale + opacity, and frame-exact lockstep synchronization with
///   top-stacked transcript messages below.
final class HomeChiefOnboardingCard: NSView {
    /// Horizontal offset reserved to align cleanly with incoming transcript bubbles.
    static let tailReach: CGFloat = 5
    static let rise: CGFloat = 6

    let model: HomeChiefOnboardingViewModel
    private let hostingBox: ChiefOnboardingHostingBox

    /// Inline 3-column Liquid Glass picker drawer that unfolds smoothly downward below the pill.
    private let inlineDrawerClip = FlippedClipView()
    private var inlinePickerSurface: OverlaySurfaceView?
    private var spring = CriticallyDampedSpring(value: 0)
    private var isOpening = false
    private var displayLink: CADisplayLink?
    private var lastTickTimestamp: CFTimeInterval = 0
    private nonisolated(unsafe) var outsideClickMonitor: Any?
    private nonisolated(unsafe) var escapeMonitor: Any?

    var state: HomeChiefOnboardingState? { model.state }
    var onAction: (HomeChiefOnboardingAction) -> Void = { _ in }
    var onInlinePickerWillOpen: () -> Void = {}
    var onInlineHeightChanged: () -> Void = {}
    var onReturnFocusToComposer: () -> Void = {}
    private(set) var scale: CGFloat = 1

    /// True while the inline 3-column picker is open or animating open/closed.
    var isInlineDrawerVisible: Bool { model.isInlinePickerOpen || spring.value > 0.001 }

    init(model: HomeChiefOnboardingViewModel = HomeChiefOnboardingViewModel(), frame: NSRect = .zero) {
        self.model = model
        self.hostingBox = ChiefOnboardingHostingBox(model: model)
        super.init(frame: frame)
        hostingBox.view.translatesAutoresizingMaskIntoConstraints = true
        addSubview(hostingBox.view)

        inlineDrawerClip.isHidden = true
        inlineDrawerClip.alphaValue = 0
        inlineDrawerClip.translatesAutoresizingMaskIntoConstraints = true
        addSubview(inlineDrawerClip)

        model.onAction = { [weak self] action in self?.onAction(action) }
        model.onToggleInlinePicker = { [weak self] in self?.toggleInlinePicker() }
        model.onLayoutChanged = { [weak self] in
            guard let self else { return }
            self.invalidateIntrinsicContentSize()
            self.needsLayout = true
            self.onInlineHeightChanged()
        }

        setAccessibilityElement(false)
        setAccessibilityRole(.group)
        setAccessibilityLabel(HomeChiefOnboardingStrings.accessibilityTitle)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated deinit {
        if let monitor = outsideClickMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = escapeMonitor { NSEvent.removeMonitor(monitor) }
    }

    nonisolated override var isFlipped: Bool { true }

    /// Shows `state` and re-measures if anything visible changed.
    func apply(_ state: HomeChiefOnboardingState) {
        guard state != model.state else { return }
        model.apply(state)
    }

    /// Updates only the queued prompt preview without disturbing picker state.
    func setQueuedPrompt(_ prompt: String?) {
        guard var current = model.state, current.queuedPrompt != prompt else { return }
        current.queuedPrompt = prompt
        model.apply(current)
    }

    /// Forgets what it showed when dismissed; the next ``apply(_:)`` starts fresh.
    func clear() {
        closeInlinePicker(animated: false, returnFocus: false)
    }

    // MARK: - Inline 3-Column Liquid Glass Drawer (120Hz Critically Damped Spring, Zero Upward Jump)

    func toggleInlinePicker() {
        if model.isInlinePickerOpen {
            closeInlinePicker(animated: true, returnFocus: true)
        } else {
            openInlinePicker()
        }
    }

    func openInlinePicker() {
        guard let engine = model.state?.engine, !engine.isChecking, !engine.isCleanMacFallback else { return }
        onInlinePickerWillOpen()
        ensureInlinePickerSurface()
        inlinePickerSurface?.applyTheme()
        model.prepareForOpen()
        model.isInlinePickerOpen = true
        isOpening = true
        inlineDrawerClip.isHidden = false
        installDismissMonitors()
        retargetInlineSpring(to: 1, token: .appear)
    }

    func closeInlinePicker(animated: Bool, returnFocus: Bool) {
        let wasVisible = model.isInlinePickerOpen || spring.target > 0 || spring.value > 0
        removeDismissMonitors()
        model.didCloseInlinePicker()
        isOpening = false
        if wasVisible {
            if animated {
                retargetInlineSpring(to: 0, token: .disappear)
            } else {
                stopDisplayLink()
                spring.snap(to: 0)
                applyInlineExpansionFrame(snapped: true)
            }
        }
        if returnFocus {
            onReturnFocusToComposer()
        } else if let window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: inlineDrawerClip) {
            window.makeFirstResponder(nil)
        }
    }

    private func ensureInlinePickerSurface() {
        guard inlinePickerSurface == nil else { return }
        let content = makeChiefModelPickerHostingView(model: model)
        content.translatesAutoresizingMaskIntoConstraints = false
        content.setAccessibilityIdentifier("cmux.home.chiefInlineModelPicker")
        let surface = Glass.makeMenuPanel(content: content, cornerRadius: 16)
        surface.wantsLayer = true
        surface.translatesAutoresizingMaskIntoConstraints = true
        inlineDrawerClip.addSubview(surface)
        inlinePickerSurface = surface
    }

    private func retargetInlineSpring(to target: CGFloat, token: MotionSpring) {
        let canMove = Motion.home.canAnimate(in: self) && Motion.home.animatesMovement(in: window)
        guard canMove else {
            // Respect Reduce Motion / animations off: snap geometry cleanly with optional enter crossfade.
            stopDisplayLink()
            spring.snap(to: target)
            applyInlineExpansionFrame(snapped: true)
            if target > 0.5, Motion.home.canAnimate(in: self), Motion.home.animatesFades, let layer = inlineDrawerClip.layer {
                _ = Motion.home.set(layer, "opacity", to: NSNumber(value: Float(1)), fade: .crossfade, from: NSNumber(value: Float(0)))
            }
            return
        }
        let params = Motion.home.spring(token)
        spring.retarget(to: target, parameters: params)
        startDisplayLink()
        applyInlineExpansionFrame(snapped: false)
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        lastTickTimestamp = CACurrentMediaTime()
        let proxy = DrawerLinkTarget(owner: self)
        // wakeup-allow: finite 120Hz critically damped inline drawer spring; invalidated immediately on settle
        let link = displayLink(target: proxy, selector: #selector(DrawerLinkTarget.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    fileprivate func stepInlineDrawer(_ link: CADisplayLink) {
        let now = link.timestamp > 0 ? link.timestamp : CACurrentMediaTime()
        let dt = min(max(now - lastTickTimestamp, 1.0 / 240.0), 1.0 / 30.0)
        lastTickTimestamp = now
        let moving = spring.step(dt: dt)
        applyInlineExpansionFrame(snapped: !moving)
        if !moving {
            stopDisplayLink()
        }
    }

    private func applyInlineExpansionFrame(snapped: Bool) {
        let p = min(max(spring.value, 0), 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if p <= 0.001 && !model.isInlinePickerOpen {
            inlineDrawerClip.alphaValue = 0
            inlineDrawerClip.isHidden = true
            inlinePickerSurface?.layer?.sublayerTransform = CATransform3DIdentity
        } else {
            inlineDrawerClip.isHidden = false
            // Crisp opacity ramp: settles slightly ahead of height on enter so text is sharp early;
            // fades cleanly and quietly on exit.
            let alpha: CGFloat = snapped ? (model.isInlinePickerOpen ? 1 : 0) : (isOpening ? min(1, p * 1.45) : p)
            inlineDrawerClip.alphaValue = alpha
            inlineDrawerClip.layer?.cornerRadius = 16 * scale
            inlineDrawerClip.layer?.cornerCurve = .continuous

            if let surface = inlinePickerSurface, let layer = surface.layer {
                if snapped || !Motion.home.animatesMovement(in: window) {
                    layer.sublayerTransform = CATransform3DIdentity
                } else {
                    // Origin-aware subtle scale (0.985 -> 1.0) anchored to the top edge beneath the pill.
                    let sFactor = 0.985 + 0.015 * p
                    let pivot = CGPoint(x: layer.bounds.midX, y: 0)
                    layer.sublayerTransform = Motion.scale(sFactor, about: pivot, in: layer)
                }
            }
        }
        onInlineHeightChanged()
        layout()
        CATransaction.commit()
    }

    private func installDismissMonitors() {
        removeDismissMonitors()
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.model.isInlinePickerOpen else { return event }
            if self.pillContainsEvent(event) { return event }
            if let window = self.window, event.window === window {
                let inDrawer = self.inlineDrawerClip.convert(event.locationInWindow, from: nil)
                if !self.inlineDrawerClip.isHidden && self.inlineDrawerClip.bounds.contains(inDrawer) {
                    return event
                }
            }
            // Click landed outside the inline picker (e.g. composer or transcript): collapse smoothly and let the click pass through.
            self.closeInlinePicker(animated: true, returnFocus: false)
            return event
        }
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, self.model.isInlinePickerOpen, event.keyCode == 53,
                  let window = self.window, event.window === window else { return event }
            if let editor = window.firstResponder as? NSTextView, editor.hasMarkedText() { return event }
            self.closeInlinePicker(animated: true, returnFocus: true)
            return nil
        }
    }

    private func removeDismissMonitors() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
        if let monitor = escapeMonitor {
            NSEvent.removeMonitor(monitor)
            escapeMonitor = nil
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            stopDisplayLink()
            removeDismissMonitors()
            if model.isInlinePickerOpen {
                closeInlinePicker(animated: false, returnFocus: false)
            }
        }
    }

    /// Returns true if `event` landed inside the inline Liquid Glass trigger pill.
    func pillContainsEvent(_ event: NSEvent) -> Bool {
        guard !isHiddenOrHasHiddenAncestor, let window, event.window === window else { return false }
        let pillRect = model.pillFrameInCard
        guard !pillRect.isEmpty else { return false }
        let local = convert(event.locationInWindow, from: nil)
        return pillRect.insetBy(dx: -2, dy: -2).contains(local)
    }

    /// Applies the active chat palette colors to the shared SwiftUI onboarding/picker theme.
    func applyColors(bubbles: HomePalette, primary _: NSColor, secondary _: NSColor, tertiary _: NSColor,
                     fill _: NSColor, hover _: NSColor, selection _: NSColor, inset _: NSColor,
                     border _: NSColor, lit _: NSColor, danger: NSColor) {
        model.applyTheme(bubbles: bubbles, danger: danger)
        inlinePickerSurface?.applyTheme()
    }

    func applyScale(_ scale: CGFloat) {
        guard self.scale != scale else { return }
        self.scale = scale
        model.scale = scale
        invalidateIntrinsicContentSize()
        needsLayout = true
        onInlineHeightChanged()
    }

    // MARK: Keyboard

    override func cancelOperation(_ sender: Any?) {
        guard !isHidden, let state else { return }
        if model.isInlinePickerOpen {
            closeInlinePicker(animated: true, returnFocus: true)
        } else if state.reopened {
            onAction(.dismiss)
            onReturnFocusToComposer()
        }
    }

    // MARK: Motion & Layout

    func animateIn() {
        wantsLayer = true
        guard let layer else { return }
        Motion.home.set(layer, "transform.translation.y", to: CGFloat(0), movementFade: .fadeIn, from: 2 * Self.rise * scale)
        Motion.home.set(layer, "opacity", to: Float(1), fade: .fadeIn, from: Float(0))
    }

    private func restingHeight(for width: CGFloat) -> CGFloat {
        hostingBox.height(for: width)
    }

    private func inlineDrawerExpandedHeight() -> CGFloat {
        (HomeChiefModelPickerView.panelHeight + 8) * scale
    }

    func currentInlineDrawerDelta() -> CGFloat {
        let p = min(max(spring.value, 0), 1)
        return (inlineDrawerExpandedHeight() * p).rounded()
    }

    func height(for width: CGFloat) -> CGFloat {
        restingHeight(for: width) + currentInlineDrawerDelta()
    }

    override func layout() {
        super.layout()
        let baseH = restingHeight(for: bounds.width)
        let restingFrame = CGRect(x: 0, y: 0, width: bounds.width, height: baseH)
        if hostingBox.view.frame != restingFrame {
            hostingBox.view.frame = restingFrame
        }

        let gap = (8 * scale).rounded()
        let fullH = (HomeChiefModelPickerView.panelHeight * scale).rounded()
        let visibleH = max(0, currentInlineDrawerDelta() - (spring.value > 0.001 ? gap : 0))
        let drawerWidth = min((HomeChiefModelPickerView.panelWidth * scale).rounded(), bounds.width)
        let drawerFrame = CGRect(x: 0, y: baseH + gap, width: drawerWidth, height: visibleH)
        if inlineDrawerClip.frame != drawerFrame {
            inlineDrawerClip.frame = drawerFrame
        }
        if let surface = inlinePickerSurface {
            let fullFrame = CGRect(x: 0, y: 0, width: drawerWidth, height: fullH)
            if surface.frame != fullFrame {
                surface.frame = fullFrame
            }
        }
    }
}

/// Exact analytical critically damped spring (`x(t) = (x0 + (v0 + ω x0) t) e^{-ω t}`):
/// zero overshoot, zero numerical drift across 60Hz/120Hz displays, and velocity-preserving on
/// mid-flight retargeting when the user clicks open/close/open rapidly.
private struct CriticallyDampedSpring {
    private(set) var value: CGFloat
    private(set) var target: CGFloat
    private var velocity: Double = 0
    private var omega: Double = 24
    private var settling = false

    init(value: CGFloat) {
        self.value = value
        self.target = value
    }

    mutating func snap(to target: CGFloat) {
        self.value = target
        self.target = target
        self.velocity = 0
        self.settling = false
    }

    mutating func retarget(to nextTarget: CGFloat, parameters: SpringParameters) {
        let distance = nextTarget - value
        omega = max(parameters.omega, 1)
        // Preserve velocity pointing toward the new target without ever permitting overshoot.
        velocity = Double(parameters.admitted(velocity: CGFloat(velocity), distance: distance))
        target = nextTarget
        settling = abs(Double(distance)) > 0.0005 || abs(velocity) > 0.0005
    }

    mutating func step(dt: Double) -> Bool {
        guard settling else { return false }
        let x0 = Double(value - target)
        let v0 = velocity
        let w = omega
        let expFactor = exp(-w * dt)
        let c = v0 + w * x0
        let x1 = (x0 + c * dt) * expFactor
        let v1 = (v0 - w * c * dt) * expFactor

        if abs(x1) < 0.0008 && abs(v1) < 0.005 {
            value = target
            velocity = 0
            settling = false
            return false
        }
        value = target + CGFloat(x1)
        velocity = v1
        return true
    }
}

private final class DrawerLinkTarget: NSObject {
    weak var owner: HomeChiefOnboardingCard?

    init(owner: HomeChiefOnboardingCard) {
        self.owner = owner
    }

    @objc @MainActor func tick(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.stepInlineDrawer(link)
    }
}

private final class FlippedClipView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }
}
