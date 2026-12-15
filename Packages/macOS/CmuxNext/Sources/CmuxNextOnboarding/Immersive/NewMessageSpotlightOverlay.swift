public import AppKit
import QuartzCore

/// Window-local target frame for Beat 4's `"1 new message"` unread divider.
public struct NewMessageSpotlightCircle: Equatable, Sendable {
    public let center: CGPoint
    public let radius: CGFloat
    public let labelSize: CGSize?

    public init(center: CGPoint, radius: CGFloat, labelSize: CGSize? = nil) {
        self.center = center
        self.radius = radius
        self.labelSize = labelSize
    }

    static let domQueryScript = """
    for (const sel of ['.cv-since__tag-words', '.cv-since__words', '.cv-since__tag-new', '.cv-since__tag', '.cv-since__line']) {
      const el = document.querySelector(sel);
      if (!el) continue;
      const r = el.getBoundingClientRect();
      const s = getComputedStyle(el);
      if (r.width > 4 && r.height > 4 && parseFloat(s.opacity || '1') > 0.05) {
        return [r.left, r.top, r.width, r.height, window.innerWidth, window.innerHeight];
      }
    }
    return null;
    """

    public static func compute(
        domRect: CGRect,
        viewportSize: CGSize,
        paneRectInWindow: NSRect,
        windowSize: CGSize
    ) -> NewMessageSpotlightCircle? {
        guard domRect.width > 4, domRect.height > 4,
              viewportSize.width > 10, viewportSize.height > 10,
              paneRectInWindow.width > 20, paneRectInWindow.height > 20,
              windowSize.width > 20, windowSize.height > 20 else { return nil }
        let scaleX = paneRectInWindow.width / viewportSize.width
        let scaleY = paneRectInWindow.height / viewportSize.height
        let cx = paneRectInWindow.minX + (domRect.minX + domRect.width * 0.5) * scaleX
        let cy = paneRectInWindow.maxY - (domRect.minY + domRect.height * 0.5) * scaleY
        guard cx >= paneRectInWindow.minX, cx <= paneRectInWindow.maxX,
              cy >= paneRectInWindow.minY, cy <= paneRectInWindow.maxY else { return nil }
        let labelW = domRect.width * scaleX
        let labelH = domRect.height * scaleY
        let halfSpan = max(labelW, labelH) * 0.5
        let radius = max(48, min(80, ceil(halfSpan + 16)))
        return NewMessageSpotlightCircle(
            center: CGPoint(x: cx, y: cy),
            radius: radius,
            labelSize: CGSize(width: labelW, height: labelH)
        )
    }

    @MainActor
    static func measure(adapter: any ImmersiveOnboardingAppAdapter) async -> NewMessageSpotlightCircle? {
        guard let window = adapter.realAppWindow() else { return nil }
        let paneID = adapter.agentChatPaneID()
        guard let paneRect = adapter.agentChatViewportRectInWindow(inPaneID: paneID),
              let raw = await adapter.callAgentChatScript(domQueryScript, arguments: [:], inPaneID: paneID, timeoutMs: 400) as? [Any],
              raw.count >= 6 else { return nil }
        let nums = raw.prefix(6).compactMap { ($0 as? NSNumber)?.doubleValue }
        guard nums.count == 6 else { return nil }
        return compute(
            domRect: CGRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3]),
            viewportSize: CGSize(width: nums[4], height: nums[5]),
            paneRectInWindow: paneRect,
            windowSize: window.frame.size
        )
    }

    /// Scrolls `"1 new message"` into view and waits until its position stabilizes across two
    /// consecutive frames so the spotlight opens cleanly with zero mid-animation jumping.
    @MainActor
    static func focusAndMeasure(
        adapter: any ImmersiveOnboardingAppAdapter,
        isAlive: @MainActor () -> Bool,
        onMeasured: @MainActor (NewMessageSpotlightCircle?) -> Void
    ) async {
        let focusScript = "return Boolean(window.__cmuxOnbFocusNewMessage && window.__cmuxOnbFocusNewMessage());"
        var focused = false
        for delayMs in [60, 180, 260, 340] {
            guard !Task.isCancelled, isAlive() else { return }
            await OnboardingClock.pause(milliseconds: delayMs, reason: "beat4-focus-new-message")
            guard !Task.isCancelled, isAlive() else { return }
            if (await adapter.callAgentChatScript(focusScript, arguments: [:], inPaneID: nil, timeoutMs: 400) as? Bool) == true {
                focused = true
                break
            }
        }
        guard focused else {
            if !Task.isCancelled, isAlive() { onMeasured(nil) }
            return
        }
        await OnboardingClock.pause(milliseconds: 300, reason: "beat4-spotlight-settle")

        var previous: NewMessageSpotlightCircle?
        for _ in 0..<6 {
            guard !Task.isCancelled, isAlive() else { return }
            if let current = await measure(adapter: adapter) {
                if let prev = previous, hypot(current.center.x - prev.center.x, current.center.y - prev.center.y) <= 2.0 {
                    onMeasured(current)
                    return
                }
                previous = current
            }
            await OnboardingClock.pause(milliseconds: 110, reason: "beat4-spotlight-stabilize")
        }
        guard !Task.isCancelled, isAlive() else { return }
        onMeasured(previous)
    }
}

/// Animated wavy underline beneath Beat 4's `"1 new message"` unread divider.
///
/// Choreography (Emil Kowalski principles):
/// 1. Draw in (420ms, `cubic-bezier(0.22, 1, 0.36, 1)`): smooth white sinusoidal wave draws
///    left-to-right directly under `"1 new message"`.
/// 2. Calm hold (950ms): completely still, zero pulsing or blackout dim.
/// 3. Reverse out (320ms, `cubic-bezier(0.4, 0, 0.2, 1)`): stroke retraces right-to-left back
///    to `strokeEnd = 0` before unlocking Beat 4's `Next` button; interruptible at any frame.
@MainActor
final class NewMessageSpotlightOverlay {
    static let drawDuration: CFTimeInterval = 0.42
    static let touchDownDuration: CFTimeInterval = 0.07
    static let exitDuration: CFTimeInterval = 0.32
    static let reducedEnterDuration: CFTimeInterval = 0.18
    static let reducedExitDuration: CFTimeInterval = 0.14
    static let holdDurationMs: Int = 950

    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    let rootLayer = CALayer()
    private let strokeLayer = CAShapeLayer()

    private(set) var isActive = false
    private(set) var currentCircle: NewMessageSpotlightCircle?
    private var generation = 0
    private var lifecycleTask: Task<Void, Never>?

    init() {
        rootLayer.masksToBounds = true
        rootLayer.isHidden = true

        strokeLayer.fillColor = nil
        strokeLayer.strokeColor = Self.whiteColor(alpha: 0.78)
        strokeLayer.lineWidth = 1.8
        strokeLayer.lineCap = .round
        strokeLayer.lineJoin = .round
        strokeLayer.strokeStart = 0
        strokeLayer.strokeEnd = 0
        strokeLayer.opacity = 0
        strokeLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        strokeLayer.shadowColor = Self.blackColor(alpha: 0.28)
        strokeLayer.shadowOpacity = 1
        strokeLayer.shadowRadius = 2.5
        strokeLayer.shadowOffset = CGSize(width: 0, height: -0.75)

        rootLayer.addSublayer(strokeLayer)
    }

    func layout(in bounds: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rootLayer.frame = bounds
        if let circle = currentCircle, bounds.width > 8, bounds.height > 8 {
            updateWaveGeometry(for: circle)
        }
        CATransaction.commit()
    }

    /// Draws the wavy underline, holds briefly, reverses the draw animation, and then completes so
    /// Beat 4's `Next` button appears cleanly right afterward.
    func presentAndWait(
        circle: NewMessageSpotlightCircle,
        in bounds: CGRect,
        reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    ) async {
        present(circle: circle, in: bounds, reduceMotion: reduceMotion, autoDismiss: true)
        for _ in 0..<4 {
            guard !Task.isCancelled, !rootLayer.isHidden, let task = lifecycleTask else { break }
            await task.value
        }
    }

    func present(
        circle: NewMessageSpotlightCircle,
        in bounds: CGRect,
        reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
        autoDismiss: Bool = true
    ) {
        guard bounds.width > 8, bounds.height > 8, !isActive else { return }

        lifecycleTask?.cancel()
        generation += 1
        let myGen = generation
        isActive = true
        currentCircle = circle

        let fadeCurve = CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0, 1) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        let drawCurve = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rootLayer.frame = bounds
        rootLayer.isHidden = false
        strokeLayer.removeAllAnimations()
        updateWaveGeometry(for: circle)

        if reduceMotion {
            strokeLayer.strokeEnd = 1
            strokeLayer.opacity = 1
            addAnim(keyPath: "opacity", from: Float(0), to: Float(1), duration: Self.reducedEnterDuration, curve: fadeCurve)
            CATransaction.commit()

            guard autoDismiss else { return }
            // task-owner: NewMessageSpotlightOverlay.lifecycleTask; cancelled on dismiss or next present.
            lifecycleTask = Task { [weak self] in
                await OnboardingClock.pause(milliseconds: Int(round(Self.reducedEnterDuration * 1000)) + Self.holdDurationMs, reason: "beat4-spotlight-reduced")
                guard let self, !Task.isCancelled, self.generation == myGen, self.isActive else { return }
                self.dismiss(animated: true, reduceMotion: true)
            }
            return
        }

        // Draw the smooth wavy underline left-to-right beneath `"1 new message"`.
        strokeLayer.opacity = 1
        strokeLayer.strokeEnd = 1
        addAnim(keyPath: "opacity", from: Float(0), to: Float(1), duration: Self.touchDownDuration, curve: fadeCurve)
        addAnim(keyPath: "strokeEnd", from: CGFloat(0), to: CGFloat(1), duration: Self.drawDuration, curve: drawCurve)
        CATransaction.commit()

        guard autoDismiss else { return }
        // task-owner: NewMessageSpotlightOverlay.lifecycleTask; cancelled on dismiss or next present.
        lifecycleTask = Task { [weak self] in
            await OnboardingClock.pause(milliseconds: Int(round(Self.drawDuration * 1000)) + Self.holdDurationMs, reason: "beat4-spotlight-hold")
            guard let self, !Task.isCancelled, self.generation == myGen, self.isActive else { return }
            self.dismiss(animated: true, reduceMotion: false)
        }
    }

    func dismiss(
        animated: Bool,
        reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    ) {
        lifecycleTask?.cancel()
        lifecycleTask = nil
        generation += 1
        let myGen = generation

        guard isActive || !rootLayer.isHidden else { return }
        isActive = false

        if !animated {
            currentCircle = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            strokeLayer.removeAllAnimations()
            strokeLayer.opacity = 0
            strokeLayer.strokeEnd = 0
            rootLayer.isHidden = true
            CATransaction.commit()
            return
        }

        let liveOpacity = strokeLayer.presentation()?.opacity ?? strokeLayer.opacity
        let liveStrokeEnd = strokeLayer.presentation()?.strokeEnd ?? strokeLayer.strokeEnd
        let dur = reduceMotion ? Self.reducedExitDuration : Self.exitDuration
        let reverseCurve = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 0.2, 1.0) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        let fadeCurve = CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0, 1) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        strokeLayer.removeAllAnimations()
        if reduceMotion {
            strokeLayer.strokeEnd = liveStrokeEnd
            strokeLayer.opacity = 0
            addAnim(keyPath: "opacity", from: liveOpacity, to: Float(0), duration: dur, curve: fadeCurve)
        } else {
            // Reverse the drawing animation right-to-left (`strokeEnd -> 0`) and tuck the final dot softly away.
            strokeLayer.strokeEnd = 0
            addAnim(keyPath: "strokeEnd", from: liveStrokeEnd, to: CGFloat(0), duration: dur, curve: reverseCurve)
            let tailFade = CAKeyframeAnimation(keyPath: "opacity") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            tailFade.values = [liveOpacity, liveOpacity, Float(0)]
            tailFade.keyTimes = [0, 0.76, 1]
            tailFade.duration = dur
            strokeLayer.opacity = 0
            strokeLayer.add(tailFade, forKey: "newMessageSpotlight.opacity")
        }
        CATransaction.commit()

        // task-owner: NewMessageSpotlightOverlay.lifecycleTask; cancelled on next present or instant dismiss.
        lifecycleTask = Task { [weak self] in
            await OnboardingClock.pause(milliseconds: Int(round(dur * 1000)) + 20, reason: "beat4-spotlight-exit")
            guard let self, !Task.isCancelled, self.generation == myGen, !self.isActive else { return }
            self.currentCircle = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.strokeLayer.removeAllAnimations()
            self.strokeLayer.strokeEnd = 0
            self.strokeLayer.opacity = 0
            self.rootLayer.isHidden = true
            CATransaction.commit()
        }
    }

    private func addAnim(keyPath: String, from: Any, to: Any, duration: CFTimeInterval, curve: CAMediaTimingFunction) {
        let anim = CABasicAnimation(keyPath: keyPath) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        anim.fromValue = from
        anim.toValue = to
        anim.duration = duration
        anim.timingFunction = curve
        strokeLayer.add(anim, forKey: "newMessageSpotlight.\(keyPath)")
    }

    private func updateWaveGeometry(for circle: NewMessageSpotlightCircle) {
        let labelW = circle.labelSize?.width ?? max(48, (circle.radius - 16) * 2)
        let labelH = circle.labelSize?.height ?? 18
        let spanW = max(36, labelW + 4)
        let amplitude: CGFloat = 1.7
        let padX: CGFloat = 8
        let padY: CGFloat = 6
        let boxW = spanW + padX * 2
        let boxH = amplitude * 2 + padY * 2
        // Position the wave directly underneath `"1 new message"` (AppKit Y-up).
        let waveCenterY = circle.center.y - labelH * 0.5 - 3.5

        strokeLayer.frame = CGRect(
            x: circle.center.x - boxW * 0.5,
            y: waveCenterY - boxH * 0.5,
            width: boxW,
            height: boxH
        )
        strokeLayer.path = Self.wavyLinePath(
            startX: padX,
            width: spanW,
            midY: boxH * 0.5,
            amplitude: amplitude
        )
    }

    /// Builds a smooth, uniform sinusoidal wave starting and ending on a crest (matching a clean
    /// wavy underline) using exact cosine-approximating cubic Bezier half-cycles.
    private static func wavyLinePath(startX: CGFloat, width: CGFloat, midY: CGFloat, amplitude: CGFloat) -> CGPath {
        let cycles = max(4, Int(round(width / 9.2)))
        let halfCycleW = width / CGFloat(cycles * 2)
        // Optimal cubic Bezier handle ratio for a cosine half-wave (max error < 0.05%).
        let k: CGFloat = 0.3642

        let path = CGMutablePath()
        path.move(to: CGPoint(x: startX, y: midY + amplitude))
        for step in 0..<(cycles * 2) {
            let x0 = startX + CGFloat(step) * halfCycleW
            let x1 = x0 + halfCycleW
            let y0 = midY + (step.isMultiple(of: 2) ? amplitude : -amplitude)
            let y1 = midY + (step.isMultiple(of: 2) ? -amplitude : amplitude)
            path.addCurve(
                to: CGPoint(x: x1, y: y1),
                control1: CGPoint(x: x0 + halfCycleW * k, y: y0),
                control2: CGPoint(x: x0 + halfCycleW * (1 - k), y: y1)
            )
        }
        return path
    }

    private static func whiteColor(alpha: CGFloat) -> CGColor {
        CGColor(colorSpace: srgbSpace, components: [1, 1, 1, alpha]) // colour-allow: approved immersive onboarding studio palette
            ?? NSColor(calibratedWhite: 1, alpha: alpha).cgColor // colour-allow: approved immersive onboarding studio palette
    }

    private static func blackColor(alpha: CGFloat) -> CGColor {
        CGColor(colorSpace: srgbSpace, components: [0, 0, 0, alpha]) // colour-allow: approved immersive onboarding studio palette
            ?? NSColor(calibratedWhite: 0, alpha: alpha).cgColor // colour-allow: approved immersive onboarding studio palette
    }
}

public extension ImmersiveOnboardingAppAdapter {
    func agentChatViewportRectInWindow(inPaneID paneID: String?) -> NSRect? { nil }
}

public extension ImmersiveOnboardingHost {
    var onNewMessageSpotlight: (@MainActor (NewMessageSpotlightCircle?) -> Void)? {
        get { nil }
        set {}
    }
}
