public import AppKit
import CmuxNextPages
import CoreGraphics
import Darwin
import QuartzCore

private typealias SkyLightMainConnectionFn = @convention(c) () -> Int32
private typealias SkyLightSetWindowTransformFn = @convention(c) (Int32, UInt32, CGAffineTransform) -> Int32
private typealias SkyLightSetWindowAlphaFn = @convention(c) (Int32, UInt32, Float) -> Int32
private typealias SkyLightUpdateGateFn = @convention(c) (Int32) -> Int32

private struct SkyLightSymbols {
    let mainConnection: SkyLightMainConnectionFn
    let setWindowTransform: SkyLightSetWindowTransformFn
    let setWindowAlpha: SkyLightSetWindowAlphaFn?
    let disableUpdate: SkyLightUpdateGateFn?
    let reenableUpdate: SkyLightUpdateGateFn?

    static let loaded: SkyLightSymbols? = {
        // AppKit links SkyLight into every macOS GUI process; RTLD_DEFAULT resolves symbols with zero dlopen lock.
        let handle = UnsafeMutableRawPointer(bitPattern: -2)
        guard let cidSym = dlsym(handle, "SLSMainConnectionID") ?? dlsym(handle, "CGSMainConnectionID"),
              let xformSym = dlsym(handle, "SLSSetWindowTransform") ?? dlsym(handle, "CGSSetWindowTransform") else {
            return nil
        }
        let alphaSym = dlsym(handle, "SLSSetWindowAlpha") ?? dlsym(handle, "CGSSetWindowAlpha")
        let disableSym = dlsym(handle, "SLSDisableUpdate") ?? dlsym(handle, "CGSDisableUpdate")
        let reenableSym = dlsym(handle, "SLSReenableUpdate") ?? dlsym(handle, "CGSReenableUpdate")
        return SkyLightSymbols(
            mainConnection: unsafeBitCast(cidSym, to: SkyLightMainConnectionFn.self),
            setWindowTransform: unsafeBitCast(xformSym, to: SkyLightSetWindowTransformFn.self),
            setWindowAlpha: alphaSym.map { unsafeBitCast($0, to: SkyLightSetWindowAlphaFn.self) },
            disableUpdate: disableSym.map { unsafeBitCast($0, to: SkyLightUpdateGateFn.self) },
            reenableUpdate: reenableSym.map { unsafeBitCast($0, to: SkyLightUpdateGateFn.self) }
        )
    }()
}

/// Instance-owned registry tracking active optical transforms and alpha locks across a live
/// `NSWindow` tree so `ShellWindow.addChildWindow` / `layoutIfNeeded` lockstep newly attached
/// child windows with zero global mutable state.
@MainActor
public final class OpticalScalerRegistry {
    private struct ActiveState {
        weak var window: NSWindow?
        var visualRect: NSRect
        var alpha: CGFloat?
    }

    private let transformedWindows = NSHashTable<NSWindow>.weakObjects()
    private var activeStates: [ObjectIdentifier: ActiveState] = [:]

    public init() {}

    /// Converts an AppKit bottom-left global screen rect to CoreGraphics top-left global origin.
    /// In macOS, CG `(0, 0)` is always the top-left of the primary screen (`NSScreen.screens[0]`).
    private static func cgOrigin(of appKitRect: NSRect) -> CGPoint {
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? NSScreen.main?.frame.maxY ?? 0
        return CGPoint(x: appKitRect.minX, y: primaryMaxY - appKitRect.maxY)
    }

    /// Recursively collects `window` plus all attached content `childWindows` in depth-first order.
    /// Skips floating `NSPanel` overlays (such as `PalettePanel`) so transient app popups closing
    /// during onboarding launch never have their `NSWindow.alphaValue` clobbered to `0`.
    private static func windowTree(root: NSWindow) -> [NSWindow] {
        var result: [NSWindow] = []
        var visited = Set<ObjectIdentifier>()
        func visit(_ win: NSWindow) {
            if win !== root, let panel = win as? NSPanel, panel.isFloatingPanel {
                return
            }
            let id = ObjectIdentifier(win)
            guard visited.insert(id).inserted else { return }
            result.append(win)
            if let children = win.childWindows {
                for child in children {
                    visit(child)
                }
            }
        }
        visit(root)
        return result
    }

    func setActiveState(window: NSWindow, visualRect: NSRect, alpha: CGFloat?) {
        activeStates[ObjectIdentifier(window)] = ActiveState(
            window: window,
            visualRect: visualRect,
            alpha: alpha
        )
    }

    func clearActiveState(for window: NSWindow) {
        activeStates.removeValue(forKey: ObjectIdentifier(window))
    }

    /// Called synchronously from `ShellWindow.addChildWindow` and `layoutIfNeeded` so any newly
    /// attached or repositioned child window immediately inherits the parent's active transform.
    public func syncIfTransformed(parent: NSWindow) {
        let id = ObjectIdentifier(parent)
        guard let state = activeStates[id], state.window === parent else { return }
        apply(window: parent, visualRect: state.visualRect, treeAlpha: state.alpha)
    }

    /// Atomically sets `alphaValue` on `window` and every attached recursive child window inside
    /// a single `SLSDisableUpdate` block so child `ChromiumPageWindow`s never float out of sync.
    public func setTreeAlpha(_ alpha: CGFloat, window: NSWindow) {
        let clamped = max(0, min(1, alpha))
        let id = ObjectIdentifier(window)
        if var state = activeStates[id] {
            state.alpha = clamped
            activeStates[id] = state
        }
        let windows = Self.windowTree(root: window)
        if let syms = SkyLightSymbols.loaded, window.windowNumber > 0 {
            let cid = syms.mainConnection()
            _ = syms.disableUpdate?(cid)
            defer { _ = syms.reenableUpdate?(cid) }
            for win in windows {
                if abs(win.alphaValue - clamped) > 0.0005 {
                    win.alphaValue = clamped
                }
                if clamped < 0.999 {
                    transformedWindows.add(win)
                }
            }
        } else {
            for win in windows {
                if abs(win.alphaValue - clamped) > 0.0005 {
                    win.alphaValue = clamped
                }
                if clamped < 0.999 {
                    transformedWindows.add(win)
                }
            }
        }
        if clamped > 0.001, let content = window.contentView {
            PageWebView.syncChromiumVisibility(in: content)
        }
    }

    /// Immediately places `window` (and all attached `childWindows`) optically at `visualRect`
    /// while keeping `window.frame` untouched at its full layout rect (zero reflow).
    public func apply(window: NSWindow, visualRect: NSRect, treeAlpha: CGFloat? = nil) {
        let parentFrame = window.frame
        guard parentFrame.width > 1, parentFrame.height > 1 else { return }

        let sx = max(0.15, visualRect.width / parentFrame.width)
        let sy = max(0.15, visualRect.height / parentFrame.height)
        let targetCG = Self.cgOrigin(of: visualRect)
        let parentCG = Self.cgOrigin(of: parentFrame)

        let isNormal = abs(sx - 1.0) < 0.0005
            && abs(sy - 1.0) < 0.0005
            && abs(targetCG.x - parentCG.x) < 0.25
            && abs(targetCG.y - parentCG.y) < 0.25

        if isNormal {
            reset(window: window)
            if let treeAlpha {
                setTreeAlpha(treeAlpha, window: window)
            }
            return
        }

        if let syms = SkyLightSymbols.loaded, window.windowNumber > 0 {
            let cid = syms.mainConnection()
            let windows = Self.windowTree(root: window)
            for win in windows {
                guard win.windowNumber > 0 else { continue }
                let winFrame = win.frame
                let relX = winFrame.minX - parentFrame.minX
                let relY = parentFrame.maxY - winFrame.maxY
                let mappedX = targetCG.x + relX * sx
                let mappedY = targetCG.y + relY * sy
                let transform = CGAffineTransform(
                    a: 1.0 / sx,
                    b: 0,
                    c: 0,
                    d: 1.0 / sy,
                    tx: -mappedX / sx,
                    ty: -mappedY / sy
                )
                _ = syms.setWindowTransform(cid, UInt32(win.windowNumber), transform)
                if let treeAlpha, abs(win.alphaValue - treeAlpha) > 0.0005 {
                    win.alphaValue = treeAlpha
                }
                transformedWindows.add(win)
            }
            return
        }

        guard let contentLayer = window.contentView?.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let cx = parentFrame.width * 0.5
        let cy = parentFrame.height * 0.5
        let targetCenterOffsetX = visualRect.midX - parentFrame.midX
        let targetCenterOffsetY = visualRect.midY - parentFrame.midY
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, cx + targetCenterOffsetX, cy + targetCenterOffsetY, 0)
        t = CATransform3DScale(t, sx, sy, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        contentLayer.transform = t
        CATransaction.commit()
        if let treeAlpha {
            setTreeAlpha(treeAlpha, window: window)
        }
    }

    /// Restores `window`, all current recursive `childWindows`, and any previously transformed
    /// window cleanly to its exact native unscaled global-origin transform `(-cgX, -cgY)`.
    public func reset(window: NSWindow?) {
        if let window {
            activeStates.removeValue(forKey: ObjectIdentifier(window))
        } else {
            activeStates.removeAll()
        }

        var toReset: [NSWindow] = []
        var visited = Set<ObjectIdentifier>()

        if let window {
            for win in Self.windowTree(root: window) {
                if visited.insert(ObjectIdentifier(win)).inserted {
                    toReset.append(win)
                }
            }
        }
        for win in transformedWindows.allObjects {
            if visited.insert(ObjectIdentifier(win)).inserted {
                toReset.append(win)
            }
        }
        transformedWindows.removeAllObjects()

        if let syms = SkyLightSymbols.loaded, !toReset.isEmpty {
            let cid = syms.mainConnection()
            _ = syms.disableUpdate?(cid)
            defer { _ = syms.reenableUpdate?(cid) }
            for win in toReset where win.windowNumber > 0 {
                let origin = Self.cgOrigin(of: win.frame)
                let normalTransform = CGAffineTransform(translationX: -origin.x, y: -origin.y)
                _ = syms.setWindowTransform(cid, UInt32(win.windowNumber), normalTransform)
            }
        }

        for win in toReset {
            if abs(win.alphaValue - 1) > 0.0005 {
                win.alphaValue = 1
            }
            if let contentLayer = win.contentView?.layer {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                contentLayer.transform = CATransform3DIdentity
                CATransaction.commit()
            }
            if let content = win.contentView {
                PageWebView.syncChromiumVisibility(in: content)
            }
        }
    }
}

/// Optically scales, repositions, and fades a live `NSWindow` AND all of its attached
/// `childWindows` at 120fps with zero layout reflow using WindowServer's `SLSSetWindowTransform`.
@MainActor
public final class RealWindowOpticalScaler: NSObject {
    public let registry: OpticalScalerRegistry

    private weak var trackedWindow: NSWindow?
    private var trackedVisualRect: NSRect?
    private var trackedAlpha: CGFloat?

    private weak var animatingWindow: NSWindow?
    private var displayLink: CADisplayLink?
    private var animStartRect: NSRect = .zero
    private var animEndRect: NSRect = .zero
    private var animStartTime: CFTimeInterval = 0
    private var animDuration: CFTimeInterval = 0.44
    private var onProgress: ((Double, Double) -> Void)?
    private var onComplete: (() -> Void)?

    private weak var alphaAnimWindow: NSWindow?
    private var alphaDisplayLink: CADisplayLink?
    private var alphaStart: CGFloat = 0
    private var alphaEnd: CGFloat = 1
    private var alphaStartRect: NSRect?
    private var alphaEndRect: NSRect?
    private var alphaStartTime: CFTimeInterval = 0
    private var alphaDuration: CFTimeInterval = 0.28
    private var onAlphaComplete: (() -> Void)?

    private weak var syncLockWindow: NSWindow?
    private var syncLockDisplayLink: CADisplayLink?
    private var syncLockRect: NSRect = .zero
    private var syncLockEndTime: CFTimeInterval = 0

    public init(registry: OpticalScalerRegistry = OpticalScalerRegistry()) {
        self.registry = registry
        super.init()
    }

    /// Sets window opacity directly in SkyLight (`SLSSetWindowAlpha`, ~0.001ms, zero AppKit flush).
    public static func setWindowAlphaFast(_ alpha: CGFloat, window: NSWindow) {
        let clamped = max(0, min(1, alpha))
        if let syms = SkyLightSymbols.loaded, let setAlpha = syms.setWindowAlpha, window.windowNumber > 0 {
            _ = setAlpha(syms.mainConnection(), UInt32(window.windowNumber), Float(clamped))
        } else {
            window.alphaValue = clamped
        }
    }

    public func setTreeAlpha(_ alpha: CGFloat, window: NSWindow) {
        registry.setTreeAlpha(alpha, window: window)
    }

    public func reset(window: NSWindow?) {
        registry.reset(window: window)
    }

    /// Applies an optical scale and registers `(window, visualRect, alpha)` in `registry` so
    /// `ShellWindow` hooks immediately lock any newly attached or moved child windows.
    public func applyTracked(window: NSWindow, visualRect: NSRect, alpha: CGFloat? = nil) {
        if let prev = trackedWindow, prev !== window {
            registry.clearActiveState(for: prev)
        }
        trackedWindow = window
        trackedVisualRect = visualRect
        if let alpha {
            trackedAlpha = max(0, min(1, alpha))
        }
        if let effective = trackedAlpha, effective > 0.001, let content = window.contentView {
            PageWebView.syncChromiumVisibility(in: content)
        }
        registry.setActiveState(window: window, visualRect: visualRect, alpha: trackedAlpha)
        registry.apply(window: window, visualRect: visualRect, treeAlpha: trackedAlpha)
    }

    /// Re-applies the active static optical scale to pick up any late-attached child windows.
    public func reapplyIfActive() {
        guard displayLink == nil,
              let window = trackedWindow,
              let rect = trackedVisualRect else { return }
        registry.apply(window: window, visualRect: rect, treeAlpha: trackedAlpha)
    }

    /// Smoothly fades `window` and all of its attached recursive child windows together at 120fps.
    public func animateAlpha(
        window: NSWindow,
        to targetAlpha: CGFloat,
        duration: CFTimeInterval = 0.28, // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        completion: (() -> Void)? = nil
    ) {
        alphaDisplayLink?.invalidate()
        alphaDisplayLink = nil
        let clampedTarget = max(0, min(1, targetAlpha))
        let current = trackedAlpha ?? window.alphaValue

        if duration <= 0.005 || abs(current - clampedTarget) < 0.001 {
            trackedAlpha = clampedTarget
            registry.setTreeAlpha(clampedTarget, window: window)
            completion?()
            return
        }

        alphaAnimWindow = window
        alphaStart = current
        alphaEnd = clampedTarget
        alphaStartRect = nil
        alphaEndRect = nil
        alphaDuration = duration
        alphaStartTime = 0
        onAlphaComplete = completion

        // wakeup-allow: finite 120Hz optical alpha fade; invalidated at rawT >= 1.0
        let link = window.displayLink(target: self, selector: #selector(handleAlphaDisplayLink(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        alphaDisplayLink = link
    }

    /// Smoothly arrives `window` (and all attached recursive child windows) at `visualRect` over
    /// `duration` (~280ms ease-out), animating alpha `0 -> 1` plus a subtle centered optical scale.
    public func animateArrival(
        window: NSWindow,
        to visualRect: NSRect,
        fromScale: CGFloat = 0.98,
        duration: CFTimeInterval = 0.28, // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        completion: (() -> Void)? = nil
    ) {
        alphaDisplayLink?.invalidate()
        alphaDisplayLink = nil
        let clampedScale = max(0.85, min(1.0, fromScale))
        let dx = visualRect.width * (1.0 - clampedScale) * 0.5
        let dy = visualRect.height * (1.0 - clampedScale) * 0.5
        let startRect = NSRect(
            x: visualRect.origin.x + dx,
            y: visualRect.origin.y + dy,
            width: visualRect.width * clampedScale,
            height: visualRect.height * clampedScale
        )

        trackedWindow = window
        if duration <= 0.005 {
            trackedVisualRect = visualRect
            trackedAlpha = 1
            registry.setActiveState(window: window, visualRect: visualRect, alpha: 1)
            registry.apply(window: window, visualRect: visualRect, treeAlpha: 1)
            completion?()
            return
        }

        trackedVisualRect = startRect
        trackedAlpha = 0
        registry.setActiveState(window: window, visualRect: startRect, alpha: 0)
        registry.apply(window: window, visualRect: startRect, treeAlpha: 0)

        alphaAnimWindow = window
        alphaStart = 0
        alphaEnd = 1
        alphaStartRect = startRect
        alphaEndRect = visualRect
        alphaDuration = duration
        alphaStartTime = 0
        onAlphaComplete = completion

        // wakeup-allow: finite 120Hz optical alpha fade; invalidated at rawT >= 1.0
        let link = window.displayLink(target: self, selector: #selector(handleAlphaDisplayLink(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        alphaDisplayLink = link
    }

    /// Re-applies `SLSSetWindowTransform` to `window` and all recursive `childWindows` on every
    /// 120Hz display frame while a native in-window animation repositions child windows.
    public func syncDuringNativeAnimation(window: NSWindow, visualRect: NSRect, duration: CFTimeInterval = 0.55) { // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        syncLockDisplayLink?.invalidate()
        syncLockDisplayLink = nil
        syncLockWindow = window
        syncLockRect = visualRect
        syncLockEndTime = CACurrentMediaTime() + max(0.05, duration)
        trackedWindow = window
        trackedVisualRect = visualRect
        registry.setActiveState(window: window, visualRect: visualRect, alpha: trackedAlpha)
        registry.apply(window: window, visualRect: visualRect, treeAlpha: trackedAlpha)
        // wakeup-allow: finite 120Hz sidebar sync lock; invalidated at syncLockEndTime
        let link = window.displayLink(target: self, selector: #selector(handleSyncLockDisplayLink(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        syncLockDisplayLink = link
    }

    public func cancel(resetWindow: Bool = false) {
        displayLink?.invalidate()
        displayLink = nil
        alphaDisplayLink?.invalidate()
        alphaDisplayLink = nil
        syncLockDisplayLink?.invalidate()
        syncLockDisplayLink = nil
        let target = animatingWindow ?? trackedWindow ?? syncLockWindow
        if let target {
            registry.clearActiveState(for: target)
        }
        animatingWindow = nil
        alphaAnimWindow = nil
        syncLockWindow = nil
        trackedWindow = nil
        trackedVisualRect = nil
        trackedAlpha = nil
        onProgress = nil
        onComplete = nil
        onAlphaComplete = nil
        if resetWindow {
            registry.reset(window: target)
        }
    }

    /// Smoothly animates `window` (and all attached child windows) optically at display refresh rate
    /// from `startRect` to `endRect`, resetting cleanly when `endRect == window.frame`.
    public func animate(
        window: NSWindow,
        from startRect: NSRect,
        to endRect: NSRect,
        duration: CFTimeInterval = 0.44, // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        onProgress: ((Double, Double) -> Void)? = nil,
        completion: (() -> Void)? = nil
    ) {
        displayLink?.invalidate()
        displayLink = nil
        alphaDisplayLink?.invalidate()
        alphaDisplayLink = nil
        syncLockDisplayLink?.invalidate()
        syncLockDisplayLink = nil
        syncLockWindow = nil
        animatingWindow = window
        trackedWindow = window
        trackedVisualRect = startRect
        trackedAlpha = 1
        animStartRect = startRect
        animEndRect = endRect
        animDuration = max(0.01, duration)
        animStartTime = 0
        self.onProgress = onProgress
        self.onComplete = completion

        registry.setActiveState(window: window, visualRect: startRect, alpha: 1)
        registry.apply(window: window, visualRect: startRect, treeAlpha: 1)

        // wakeup-allow: finite 440ms 120Hz optical scale transition; invalidated at rawT >= 1.0
        let link = window.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    /// Evaluates cubic-bezier(x1, y1, x2, y2) at input fraction `t` in [0, 1] using Newton-Raphson.
    private static func cubicBezier(_ t: Double, x1: Double, y1: Double, x2: Double, y2: Double) -> Double {
        if t <= 0 { return 0 }
        if t >= 1 { return 1 }
        func sampleX(_ u: Double) -> Double {
            let inv = 1 - u
            return 3 * inv * inv * u * x1 + 3 * inv * u * u * x2 + u * u * u
        }
        func derivX(_ u: Double) -> Double {
            let inv = 1 - u
            return 3 * inv * inv * x1 + 6 * inv * u * (x2 - x1) + 3 * u * u * (1 - x2)
        }
        func sampleY(_ u: Double) -> Double {
            let inv = 1 - u
            return 3 * inv * inv * u * y1 + 3 * inv * u * u * y2 + u * u * u
        }
        var u = t
        for _ in 0..<6 {
            let err = sampleX(u) - t
            if abs(err) < 1e-6 { break }
            let d = derivX(u)
            if abs(d) < 1e-6 { break }
            u = max(0, min(1, u - err / d))
        }
        return sampleY(u)
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        guard let window = animatingWindow else {
            cancel(resetWindow: false)
            return
        }
        let ts = link.timestamp
        if animStartTime == 0 {
            animStartTime = ts - 0.008
        }
        let elapsed = max(0, ts - animStartTime)
        let rawT = max(0, min(1, elapsed / animDuration))
        let eased = Self.cubicBezier(rawT, x1: 0.25, y1: 0.46, x2: 0.45, y2: 0.94)

        let rect = NSRect(
            x: animStartRect.origin.x + (animEndRect.origin.x - animStartRect.origin.x) * eased,
            y: animStartRect.origin.y + (animEndRect.origin.y - animStartRect.origin.y) * eased,
            width: animStartRect.width + (animEndRect.width - animStartRect.width) * eased,
            height: animStartRect.height + (animEndRect.height - animStartRect.height) * eased
        )
        trackedVisualRect = rect
        registry.setActiveState(window: window, visualRect: rect, alpha: trackedAlpha)
        registry.apply(window: window, visualRect: rect, treeAlpha: trackedAlpha)
        onProgress?(rawT, eased)

        if rawT >= 1.0 {
            let done = onComplete
            displayLink?.invalidate()
            displayLink = nil
            animatingWindow = nil
            trackedVisualRect = nil
            registry.clearActiveState(for: window)
            registry.reset(window: window)
            registry.setTreeAlpha(1, window: window)
            onProgress = nil
            onComplete = nil
            done?()
        }
    }

    @objc private func handleAlphaDisplayLink(_ link: CADisplayLink) {
        guard let window = alphaAnimWindow else {
            alphaDisplayLink?.invalidate()
            alphaDisplayLink = nil
            return
        }
        if alphaStartTime == 0 {
            alphaStartTime = link.timestamp - 0.008
        }
        let elapsed = max(0, link.timestamp - alphaStartTime)
        let rawT = max(0, min(1, elapsed / alphaDuration))
        let eased = Self.cubicBezier(rawT, x1: 0.25, y1: 0.46, x2: 0.45, y2: 0.94)
        let alpha = alphaStart + (alphaEnd - alphaStart) * CGFloat(eased)
        trackedAlpha = alpha

        if let sRect = alphaStartRect, let eRect = alphaEndRect {
            let rect = NSRect(
                x: sRect.origin.x + (eRect.origin.x - sRect.origin.x) * eased,
                y: sRect.origin.y + (eRect.origin.y - sRect.origin.y) * eased,
                width: sRect.width + (eRect.width - sRect.width) * eased,
                height: sRect.height + (eRect.height - sRect.height) * eased
            )
            trackedVisualRect = rect
            registry.setActiveState(window: window, visualRect: rect, alpha: alpha)
            registry.apply(window: window, visualRect: rect, treeAlpha: alpha)
        } else {
            registry.setTreeAlpha(alpha, window: window)
        }

        if rawT >= 1.0 {
            let done = onAlphaComplete
            let finalRect = alphaEndRect
            let finalAlpha = alphaEnd
            alphaDisplayLink?.invalidate()
            alphaDisplayLink = nil
            alphaAnimWindow = nil
            alphaStartRect = nil
            alphaEndRect = nil
            onAlphaComplete = nil
            if finalAlpha > 0.001, let content = window.contentView {
                PageWebView.syncChromiumVisibility(in: content)
                if let finalRect {
                    registry.apply(window: window, visualRect: finalRect, treeAlpha: finalAlpha)
                } else {
                    registry.setTreeAlpha(finalAlpha, window: window)
                }
            }
            done?()
        }
    }

    @objc private func handleSyncLockDisplayLink(_ link: CADisplayLink) {
        guard let window = syncLockWindow else {
            syncLockDisplayLink?.invalidate()
            syncLockDisplayLink = nil
            return
        }
        registry.apply(window: window, visualRect: syncLockRect, treeAlpha: trackedAlpha)
        if CACurrentMediaTime() >= syncLockEndTime {
            syncLockDisplayLink?.invalidate()
            syncLockDisplayLink = nil
            syncLockWindow = nil
        }
    }
}
