public import AppKit
import QuartzCore

/// Window-local circular spotlight aperture targeting Beat 4's `"1 new message"` unread divider.
public struct NewMessageSpotlightCircle: Equatable, Sendable {
    public let center: CGPoint
    public let radius: CGFloat

    public init(center: CGPoint, radius: CGFloat) {
        self.center = center
        self.radius = radius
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
        let halfSpan = max(domRect.width * scaleX, domRect.height * scaleY) * 0.5
        let radius = max(48, min(80, ceil(halfSpan + 16)))
        return NewMessageSpotlightCircle(center: CGPoint(x: cx, y: cy), radius: radius)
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

/// GPU-evaluated soft radial spotlight overlay for Beat 4's `"1 new message"` divider.
///
/// Choreography:
/// 1. Veil in (240ms, `cubic-bezier(0.32, 0.72, 0, 1)`): whole window smoothly dims into a uniform
///    dark overlay (`rgba(0, 0, 0, 0.84)`).
/// 2. Spotlight bloom (380ms, `cubic-bezier(0.22, 1, 0.36, 1)`): crisp radial aperture opens around
///    `"1 new message"` with a subtle neutral beam lift and eased cubic falloff (silent focus).
/// 3. Calm hold (1500ms): zero pulsing or jumping.
/// 4. Release out (260ms, `cubic-bezier(0.32, 0.72, 0, 1)`): aperture widens gently outward while
///    fading out; interruptible at any frame from live `presentation()` state.
@MainActor
final class NewMessageSpotlightOverlay {
    static let veilInDuration: CFTimeInterval = 0.24
    static let bloomDelayMs: Int = 220
    static let bloomDuration: CFTimeInterval = 0.38
    static let exitDuration: CFTimeInterval = 0.26
    static let reducedEnterDuration: CFTimeInterval = 0.18
    static let reducedExitDuration: CFTimeInterval = 0.14
    static let holdDurationMs: Int = 1500
    static let scrimAlpha: CGFloat = 0.84
    static let beamHighlightAlpha: CGFloat = 0.065
    static let featherWidth: CGFloat = 28

    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    let rootLayer = CALayer()
    private let gradientLayer = CAGradientLayer()

    private(set) var isActive = false
    private(set) var currentCircle: NewMessageSpotlightCircle?
    private var gradientRadius: CGFloat = 1
    private var generation = 0
    private var lifecycleTask: Task<Void, Never>?

    init() {
        rootLayer.masksToBounds = true
        rootLayer.isHidden = true

        gradientLayer.type = .radial
        gradientLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        gradientLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        gradientLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        gradientLayer.opacity = 0
        gradientLayer.colors = Self.uniformColors()
        gradientLayer.locations = Self.collapsedLocations()
        rootLayer.addSublayer(gradientLayer)
    }

    func layout(in bounds: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rootLayer.frame = bounds
        if let circle = currentCircle, bounds.width > 8, bounds.height > 8 {
            let neededR = max(ceil(hypot(bounds.width, bounds.height)), 1)
            if abs(neededR - gradientRadius) > 1 {
                updateGradientFrame(center: circle.center, radius: neededR)
                if isActive { gradientLayer.locations = Self.spotlightLocations(clearRadius: circle.radius, maxRadius: neededR) }
            }
        }
        CATransaction.commit()
    }

    /// Presents the spotlight and suspends until its exit fade-out finishes (either automatically
    /// or after an early user dismissal) so Beat 4's `Next` button appears cleanly afterward.
    func presentAndWait(
        circle: NewMessageSpotlightCircle,
        in bounds: CGRect,
        reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
        onBloom: (@MainActor () -> Void)? = nil
    ) async {
        present(circle: circle, in: bounds, reduceMotion: reduceMotion, autoDismiss: true, onBloom: onBloom)
        for _ in 0..<4 {
            guard !Task.isCancelled, !rootLayer.isHidden, let task = lifecycleTask else { break }
            await task.value
        }
    }

    func present(
        circle: NewMessageSpotlightCircle,
        in bounds: CGRect,
        reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
        autoDismiss: Bool = true,
        onBloom: (@MainActor () -> Void)? = nil
    ) {
        guard bounds.width > 8, bounds.height > 8, !isActive else { return }

        lifecycleTask?.cancel()
        generation += 1
        let myGen = generation
        isActive = true
        currentCircle = circle

        let maxR = max(ceil(hypot(bounds.width, bounds.height)), 1)
        let targetLocations = Self.spotlightLocations(clearRadius: circle.radius, maxRadius: maxR)
        let targetColors = Self.spotlightColors()
        let enterCurve = CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0, 1) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)

        if reduceMotion {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            rootLayer.frame = bounds
            rootLayer.isHidden = false
            gradientLayer.removeAllAnimations()
            updateGradientFrame(center: circle.center, radius: maxR)
            gradientLayer.colors = targetColors
            gradientLayer.locations = targetLocations
            gradientLayer.opacity = 1
            addAnim(keyPath: "opacity", from: Float(0), to: Float(1), duration: Self.reducedEnterDuration, curve: enterCurve)
            CATransaction.commit()
            onBloom?()

            guard autoDismiss else { return }
            // task-owner: NewMessageSpotlightOverlay.lifecycleTask; cancelled on dismiss or next present.
            lifecycleTask = Task { [weak self] in
                await OnboardingClock.pause(milliseconds: Int(round(Self.reducedEnterDuration * 1000)) + Self.holdDurationMs, reason: "beat4-spotlight-reduced")
                guard let self, !Task.isCancelled, self.generation == myGen, self.isActive else { return }
                self.dismiss(animated: true, reduceMotion: true)
            }
            return
        }

        // Phase 1: Whole window smoothly settles into a clean, uniform dark overlay.
        let collapsedLocs = Self.collapsedLocations()
        let uniformCols = Self.uniformColors()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rootLayer.frame = bounds
        rootLayer.isHidden = false
        gradientLayer.removeAllAnimations()
        updateGradientFrame(center: circle.center, radius: maxR)
        gradientLayer.colors = uniformCols
        gradientLayer.locations = collapsedLocs
        gradientLayer.opacity = 1
        addAnim(keyPath: "opacity", from: Float(0), to: Float(1), duration: Self.veilInDuration, curve: enterCurve)
        CATransaction.commit()

        // Phase 2: Smoothly bloom the soft circular spotlight open around `"1 new message"`, hold, then release.
        // task-owner: NewMessageSpotlightOverlay.lifecycleTask; cancelled on dismiss or next present.
        lifecycleTask = Task { [weak self] in
            await OnboardingClock.pause(milliseconds: Self.bloomDelayMs, reason: "beat4-spotlight-veil")
            guard let self, !Task.isCancelled, self.generation == myGen, self.isActive else { return }

            let bloomCurve = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.addAnim(keyPath: "locations", from: collapsedLocs, to: targetLocations, duration: Self.bloomDuration, curve: bloomCurve)
            self.addAnim(keyPath: "colors", from: uniformCols, to: targetColors, duration: Self.bloomDuration, curve: bloomCurve)
            self.gradientLayer.locations = targetLocations
            self.gradientLayer.colors = targetColors
            CATransaction.commit()
            onBloom?()

            guard autoDismiss else { return }
            await OnboardingClock.pause(milliseconds: Int(round(Self.bloomDuration * 1000)) + Self.holdDurationMs, reason: "beat4-spotlight-hold")
            guard !Task.isCancelled, self.generation == myGen, self.isActive else { return }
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
            gradientLayer.removeAllAnimations()
            gradientLayer.opacity = 0
            gradientLayer.colors = Self.uniformColors()
            gradientLayer.locations = Self.collapsedLocations()
            rootLayer.isHidden = true
            CATransaction.commit()
            return
        }

        let liveOpacity = gradientLayer.presentation()?.opacity ?? gradientLayer.opacity
        let liveLocations = gradientLayer.presentation()?.locations ?? gradientLayer.locations ?? Self.collapsedLocations()
        let liveColors = gradientLayer.presentation()?.colors ?? gradientLayer.colors ?? Self.spotlightColors()
        let dur = reduceMotion ? Self.reducedExitDuration : Self.exitDuration
        let exitCurve = CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0, 1) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        let expandedLocations = currentCircle.map {
            Self.spotlightLocations(clearRadius: $0.radius * 1.9, maxRadius: gradientRadius, feather: Self.featherWidth * 1.8)
        } ?? liveLocations

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.removeAllAnimations()
        gradientLayer.colors = liveColors
        gradientLayer.opacity = 0
        addAnim(keyPath: "opacity", from: liveOpacity, to: Float(0), duration: dur, curve: exitCurve)
        if !reduceMotion && liveLocations.count == expandedLocations.count {
            gradientLayer.locations = expandedLocations
            addAnim(keyPath: "locations", from: liveLocations, to: expandedLocations, duration: dur, curve: exitCurve)
        }
        CATransaction.commit()

        // task-owner: NewMessageSpotlightOverlay.lifecycleTask; cancelled on next present or instant dismiss.
        lifecycleTask = Task { [weak self] in
            await OnboardingClock.pause(milliseconds: Int(round(dur * 1000)) + 20, reason: "beat4-spotlight-exit")
            guard let self, !Task.isCancelled, self.generation == myGen, !self.isActive else { return }
            self.currentCircle = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.gradientLayer.removeAllAnimations()
            self.gradientLayer.colors = Self.uniformColors()
            self.gradientLayer.locations = Self.collapsedLocations()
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
        gradientLayer.add(anim, forKey: "newMessageSpotlight.\(keyPath)")
    }

    private func updateGradientFrame(center: CGPoint, radius: CGFloat) {
        gradientRadius = radius
        let side = radius * 2
        gradientLayer.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        gradientLayer.position = center
    }

    private static func shadeColor(white: CGFloat, alpha: CGFloat) -> CGColor {
        CGColor(colorSpace: srgbSpace, components: [white, white, white, alpha]) // colour-allow: approved immersive onboarding studio palette
            ?? NSColor(calibratedWhite: white, alpha: alpha).cgColor // colour-allow: approved immersive onboarding studio palette
    }

    private static func uniformColors() -> [CGColor] {
        let solid = shadeColor(white: 0, alpha: scrimAlpha)
        return [solid, solid, solid, solid, solid, solid, solid]
    }

    private static func spotlightColors() -> [CGColor] {
        let a = scrimAlpha
        return [
            shadeColor(white: 1, alpha: beamHighlightAlpha),
            shadeColor(white: 1, alpha: beamHighlightAlpha * 0.45),
            shadeColor(white: 0, alpha: 0),
            shadeColor(white: 0, alpha: a * 0.14),
            shadeColor(white: 0, alpha: a * 0.44),
            shadeColor(white: 0, alpha: a * 0.82),
            shadeColor(white: 0, alpha: a),
        ]
    }

    private static func collapsedLocations() -> [NSNumber] {
        [0.0, 0.001, 0.004, 0.008, 0.012, 0.016, 0.018]
    }

    private static func spotlightLocations(clearRadius: CGFloat, maxRadius: CGFloat, feather: CGFloat = featherWidth) -> [NSNumber] {
        let r = max(maxRadius, 1)
        func norm(_ pt: CGFloat) -> NSNumber { NSNumber(value: Double(min(1, max(0, pt / r)))) }
        return [
            0.0, norm(clearRadius * 0.78), norm(clearRadius), norm(clearRadius + feather * 0.22),
            norm(clearRadius + feather * 0.48), norm(clearRadius + feather * 0.78), norm(clearRadius + feather),
        ]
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
