public import AppKit
import QuartzCore

/// Native macOS arrow cursor (`NSCursor.arrow`) overlay for Beat 1's sidebar `+` click.
///
/// Choreography (Emil Kowalski principles):
/// 1. Glide in (560ms, `cubic-bezier(0.22, 1, 0.36, 1)`): authentic `NSCursor.arrow` fades in
///    while sweeping along a gentle organic arc from the upper-left chat area onto sidebar `+`.
/// 2. Hover settle (90ms): native-style translucent button tile fades in behind `+` as the tip lands.
/// 3. Click press (75ms): arrow scales subtly (`0.88`) around its exact hotspot tip, press tile deepens,
///    a subtle concentric click ring expands, and `onMouseDown()` plays the crisp mouse-click sound.
/// 4. Release & exit: `performClick` returns immediately on click release so `New Workspace` opens on
///    that exact frame while the cursor releases (`110ms`) and drifts gently out (`220ms`).
@MainActor
public final class NativeClickCursorOverlay {
    static let glideDuration: CFTimeInterval = 0.56
    static let fadeInDuration: CFTimeInterval = 0.14
    static let hoverLeadMs: Int = 490
    static let hoverDwellAfterLeadMs: Int = 160
    static let pressDownDuration: CFTimeInterval = 0.075
    static let pressDownMs: Int = 75
    static let releaseDuration: CFTimeInterval = 0.11
    static let exitHoldMs: Int = 150
    static let exitDuration: CFTimeInterval = 0.22
    static let hoverFadeInDuration: CFTimeInterval = 0.10
    static let hoverFadeOutDuration: CFTimeInterval = 0.14
    static let rippleDuration: CFTimeInterval = 0.28
    static let reducedFadeDuration: CFTimeInterval = 0.12
    static let hoverTileSide: CGFloat = 26

    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let hoverColor = whiteColor(alpha: 0.11)
    private static let pressColor = whiteColor(alpha: 0.22)
    private static let rippleColor = whiteColor(alpha: 0.34)
    private static let shadowColor = CGColor(colorSpace: srgbSpace, components: [0, 0, 0, 1]) // colour-allow: approved immersive onboarding studio palette
        ?? NSColor.black.cgColor // colour-allow: approved immersive onboarding studio palette

    public let rootLayer = CALayer()
    private let hoverTileLayer = CALayer()
    private let rippleLayer = CAShapeLayer()
    private let cursorLayer = CALayer()

    public private(set) var isActive = false
    private var generation = 0
    private var exitTask: Task<Void, Never>?

    public init() {
        let noActions: [String: any CAAction] = [
            "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
            "hidden": NSNull(), "opacity": NSNull(), "backgroundColor": NSNull(),
            "transform": NSNull(), "path": NSNull(), "contents": NSNull(),
        ]
        for layer in [rootLayer, hoverTileLayer, rippleLayer, cursorLayer] { layer.actions = noActions }
        rootLayer.masksToBounds = true
        rootLayer.isHidden = true

        hoverTileLayer.bounds = CGRect(x: 0, y: 0, width: Self.hoverTileSide, height: Self.hoverTileSide)
        hoverTileLayer.cornerRadius = 7
        hoverTileLayer.cornerCurve = .continuous
        hoverTileLayer.backgroundColor = Self.hoverColor
        hoverTileLayer.opacity = 0
        rootLayer.addSublayer(hoverTileLayer)

        rippleLayer.bounds = CGRect(x: 0, y: 0, width: 24, height: 24)
        rippleLayer.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 24, height: 24), transform: nil)
        rippleLayer.fillColor = nil
        rippleLayer.strokeColor = Self.rippleColor
        rippleLayer.lineWidth = 1.25
        rippleLayer.opacity = 0
        rootLayer.addSublayer(rippleLayer)

        cursorLayer.contentsGravity = .resizeAspect
        cursorLayer.magnificationFilter = .linear
        cursorLayer.minificationFilter = .trilinear
        cursorLayer.shadowColor = Self.shadowColor
        cursorLayer.shadowOpacity = 0.42
        cursorLayer.shadowRadius = 1.5
        cursorLayer.shadowOffset = CGSize(width: 0, height: -1.5)
        cursorLayer.opacity = 0
        rootLayer.addSublayer(cursorLayer)
    }

    public static func targetPoint(from metrics: SplashSidebarMetrics, in bounds: CGRect) -> CGPoint? {
        let x = CGFloat(metrics.plusCenterX)
        let y = bounds.height - CGFloat(metrics.plusCenterY)
        guard bounds.width > 40, bounds.height > 40,
              x > 8, x < bounds.width - 8,
              y > 8, y < bounds.height - 8 else { return nil }
        return CGPoint(x: x, y: y)
    }

    private static let easeOutTiming = CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
    private static let smoothGlideTiming = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)

    public func layout(in bounds: CGRect) {
        guard rootLayer.frame != bounds else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rootLayer.frame = bounds
        CATransaction.commit()
    }

    /// Glides the native macOS pointer onto `target` (window-local bottom-left coords), clicks with
    /// tactile feedback, invokes `onMouseDown` on the press frame, and returns right on click release
    /// while fading the pointer smoothly away.
    public func performClick(
        at target: CGPoint,
        in bounds: CGRect,
        backingScale: CGFloat = 2,
        reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
        onMouseDown: @MainActor () -> Void
    ) async {
        guard bounds.width > 40, bounds.height > 40 else { return }

        exitTask?.cancel()
        exitTask = nil
        generation += 1
        let myGen = generation
        isActive = true

        // Offset tip 1.5pt down-right of exact `+` crosshairs so the black arrow body keeps `+` readable.
        let clickTip = CGPoint(x: target.x + 1.5, y: target.y - 1.5)
        configureCursorImage(backingScale: backingScale)

        let easeOut = Self.easeOutTiming
        let smoothGlide = Self.smoothGlideTiming

        if reduceMotion {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            rootLayer.frame = bounds
            rootLayer.isHidden = false
            resetSublayers(target: target, cursorPosition: clickTip)
            hoverTileLayer.opacity = 1
            cursorLayer.opacity = 1
            addBasic(to: hoverTileLayer, keyPath: "opacity", from: Float(0), to: Float(1), duration: Self.reducedFadeDuration, curve: easeOut)
            addBasic(to: cursorLayer, keyPath: "opacity", from: Float(0), to: Float(1), duration: Self.reducedFadeDuration, curve: easeOut)
            CATransaction.commit()

            await OnboardingClock.pause(milliseconds: 220, reason: "beat1-cursor-reduced-hover")
            guard !Task.isCancelled, generation == myGen else { dismiss(animated: false); return }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hoverTileLayer.backgroundColor = Self.pressColor
            CATransaction.commit()
            onMouseDown()

            await OnboardingClock.pause(milliseconds: Self.pressDownMs, reason: "beat1-cursor-reduced-press")
            guard !Task.isCancelled, generation == myGen else { dismiss(animated: false); return }

            scheduleExit(from: clickTip, generation: myGen, reduceMotion: true)
            return
        }

        let start = CGPoint(
            x: min(bounds.width - 40, clickTip.x + 210),
            y: max(40, clickTip.y - 175)
        )
        let mid = CGPoint(x: (start.x + clickTip.x) * 0.5, y: (start.y + clickTip.y) * 0.5)
        let control = CGPoint(
            x: min(bounds.width - 20, mid.x + 24),
            y: min(bounds.height - 20, mid.y + 22)
        )
        let path = CGMutablePath()
        path.move(to: start)
        path.addQuadCurve(to: clickTip, control: control)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rootLayer.frame = bounds
        rootLayer.isHidden = false
        resetSublayers(target: target, cursorPosition: clickTip)
        cursorLayer.opacity = 1

        let glide = CAKeyframeAnimation(keyPath: "position") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        glide.path = path
        glide.calculationMode = .paced
        glide.duration = Self.glideDuration
        glide.timingFunction = smoothGlide
        cursorLayer.add(glide, forKey: "nativeClickCursor.glide")
        addBasic(to: cursorLayer, keyPath: "opacity", from: Float(0), to: Float(1), duration: Self.fadeInDuration, curve: easeOut)
        CATransaction.commit()

        await OnboardingClock.pause(milliseconds: Self.hoverLeadMs, reason: "beat1-cursor-glide")
        guard !Task.isCancelled, generation == myGen else { dismiss(animated: false); return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hoverTileLayer.opacity = 1
        addBasic(to: hoverTileLayer, keyPath: "opacity", from: Float(0), to: Float(1), duration: Self.hoverFadeInDuration, curve: easeOut)
        CATransaction.commit()

        await OnboardingClock.pause(milliseconds: Self.hoverDwellAfterLeadMs, reason: "beat1-cursor-hover")
        guard !Task.isCancelled, generation == myGen else { dismiss(animated: false); return }

        let pressedTransform = CATransform3DMakeScale(0.88, 0.88, 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.transform = pressedTransform
        addBasic(
            to: cursorLayer,
            keyPath: "transform",
            from: NSValue(caTransform3D: CATransform3DIdentity),
            to: NSValue(caTransform3D: pressedTransform),
            duration: Self.pressDownDuration,
            curve: easeOut
        )
        hoverTileLayer.backgroundColor = Self.pressColor
        addBasic(to: hoverTileLayer, keyPath: "backgroundColor", from: Self.hoverColor, to: Self.pressColor, duration: Self.pressDownDuration, curve: easeOut)

        rippleLayer.removeAllAnimations()
        rippleLayer.opacity = 0
        rippleLayer.transform = CATransform3DMakeScale(1.65, 1.65, 1)
        addBasic(to: rippleLayer, keyPath: "opacity", from: Float(0.9), to: Float(0), duration: Self.rippleDuration, curve: smoothGlide)
        addBasic(
            to: rippleLayer,
            keyPath: "transform",
            from: NSValue(caTransform3D: CATransform3DMakeScale(0.85, 0.85, 1)),
            to: NSValue(caTransform3D: CATransform3DMakeScale(1.65, 1.65, 1)),
            duration: Self.rippleDuration,
            curve: smoothGlide
        )
        CATransaction.commit()
        onMouseDown()

        await OnboardingClock.pause(milliseconds: Self.pressDownMs, reason: "beat1-cursor-press")
        guard !Task.isCancelled, generation == myGen else { dismiss(animated: false); return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.transform = CATransform3DIdentity
        addBasic(
            to: cursorLayer,
            keyPath: "transform",
            from: NSValue(caTransform3D: pressedTransform),
            to: NSValue(caTransform3D: CATransform3DIdentity),
            duration: Self.releaseDuration,
            curve: easeOut
        )
        hoverTileLayer.opacity = 0
        addBasic(to: hoverTileLayer, keyPath: "opacity", from: Float(1), to: Float(0), duration: Self.hoverFadeOutDuration, curve: easeOut)
        CATransaction.commit()

        scheduleExit(from: clickTip, generation: myGen, reduceMotion: false)
    }

    public func dismiss(animated: Bool) {
        exitTask?.cancel()
        exitTask = nil
        generation += 1
        guard isActive || !rootLayer.isHidden else { return }
        isActive = false

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.removeAllAnimations()
        hoverTileLayer.removeAllAnimations()
        rippleLayer.removeAllAnimations()
        cursorLayer.opacity = 0
        cursorLayer.transform = CATransform3DIdentity
        hoverTileLayer.opacity = 0
        hoverTileLayer.backgroundColor = Self.hoverColor
        rippleLayer.opacity = 0
        rippleLayer.transform = CATransform3DIdentity
        rootLayer.isHidden = true
        CATransaction.commit()
    }

    private func scheduleExit(from clickTip: CGPoint, generation myGen: Int, reduceMotion: Bool) {
        // task-owner: NativeClickCursorOverlay.exitTask; cancelled on dismiss or next performClick.
        exitTask = Task { [weak self] in
            if reduceMotion {
                await OnboardingClock.pause(milliseconds: 90, reason: "beat1-cursor-reduced-hold")
                guard let self, !Task.isCancelled, self.generation == myGen else { return }
                let curve = CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0, 1) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.hoverTileLayer.opacity = 0
                self.cursorLayer.opacity = 0
                self.addBasic(to: self.hoverTileLayer, keyPath: "opacity", from: Float(1), to: Float(0), duration: Self.reducedFadeDuration, curve: curve)
                self.addBasic(to: self.cursorLayer, keyPath: "opacity", from: Float(1), to: Float(0), duration: Self.reducedFadeDuration, curve: curve)
                CATransaction.commit()
                await OnboardingClock.pause(milliseconds: Int(round(Self.reducedFadeDuration * 1000)) + 20, reason: "beat1-cursor-reduced-exit")
                guard !Task.isCancelled, self.generation == myGen else { return }
                self.dismiss(animated: false)
                return
            }

            await OnboardingClock.pause(milliseconds: Self.exitHoldMs, reason: "beat1-cursor-exit-hold")
            guard let self, !Task.isCancelled, self.generation == myGen else { return }
            let exitCurve = CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0, 1) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            let driftEnd = CGPoint(x: clickTip.x + 14, y: clickTip.y - 10)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.cursorLayer.position = driftEnd
            self.cursorLayer.opacity = 0
            self.addBasic(to: self.cursorLayer, keyPath: "position", from: NSValue(point: clickTip), to: NSValue(point: driftEnd), duration: Self.exitDuration, curve: exitCurve)
            self.addBasic(to: self.cursorLayer, keyPath: "opacity", from: Float(1), to: Float(0), duration: Self.exitDuration, curve: exitCurve)
            CATransaction.commit()

            await OnboardingClock.pause(milliseconds: Int(round(Self.exitDuration * 1000)) + 20, reason: "beat1-cursor-exit")
            guard !Task.isCancelled, self.generation == myGen else { return }
            self.dismiss(animated: false)
        }
    }

    private func resetSublayers(target: CGPoint, cursorPosition: CGPoint) {
        hoverTileLayer.removeAllAnimations()
        hoverTileLayer.position = target
        hoverTileLayer.backgroundColor = Self.hoverColor
        hoverTileLayer.opacity = 0

        rippleLayer.removeAllAnimations()
        rippleLayer.position = target
        rippleLayer.opacity = 0
        rippleLayer.transform = CATransform3DIdentity

        cursorLayer.removeAllAnimations()
        cursorLayer.transform = CATransform3DIdentity
        cursorLayer.position = cursorPosition
        cursorLayer.opacity = 0
    }

    private func configureCursorImage(backingScale: CGFloat) {
        let scale = max(1, backingScale)
        let arrow = NSCursor.arrow
        let size = arrow.image.size
        let resolvedSize = (size.width > 1 && size.height > 1) ? size : CGSize(width: 28, height: 40)
        let hotSpot = (size.width > 1 && size.height > 1) ? arrow.hotSpot : CGPoint(x: 5, y: 5)
        cursorLayer.bounds = CGRect(origin: .zero, size: resolvedSize)
        cursorLayer.anchorPoint = CGPoint(
            x: max(0, min(1, hotSpot.x / resolvedSize.width)),
            y: max(0, min(1, 1.0 - hotSpot.y / resolvedSize.height))
        )
        cursorLayer.contentsScale = scale
        if size.width > 1 && size.height > 1 {
            var proposed = NSRect(origin: .zero, size: size)
            let cg = arrow.image.cgImage(
                forProposedRect: &proposed,
                context: nil,
                hints: [.ctm: AffineTransform(scale: scale)]
            )
            cursorLayer.contents = cg ?? arrow.image.layerContents(forContentsScale: scale)
        }
    }

    private func addBasic(to layer: CALayer, keyPath: String, from: Any, to: Any, duration: CFTimeInterval, curve: CAMediaTimingFunction) {
        let anim = CABasicAnimation(keyPath: keyPath) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        anim.fromValue = from
        anim.toValue = to
        anim.duration = duration
        anim.timingFunction = curve
        layer.add(anim, forKey: "nativeClickCursor.\(keyPath)")
    }

    private static func whiteColor(alpha: CGFloat) -> CGColor {
        CGColor(colorSpace: srgbSpace, components: [1, 1, 1, alpha]) // colour-allow: approved immersive onboarding studio palette
            ?? NSColor(calibratedWhite: 1, alpha: alpha).cgColor // colour-allow: approved immersive onboarding studio palette
    }
}
