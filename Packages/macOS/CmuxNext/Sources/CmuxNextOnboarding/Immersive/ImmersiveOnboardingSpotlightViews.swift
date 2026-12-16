import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextPages
import CmuxNextWakeups
import QuartzCore

@MainActor
final class OnboardingSpotlightMaskView: NSView {
    private let dimLayer = CAShapeLayer()
    private let wholeDimLayer = CALayer()
    private let newMessageSpotlight = NewMessageSpotlightOverlay()
    private let nativeClickCursor = NativeClickCursorOverlay()
    private let pointerHost: SidebarClickPointerNSView
    private let keystrokeHUDHost: KeystrokeHUDNSView
    private var keystrokeHUDHideTask: Task<Void, Never>?
    private var keystrokeHUDCommittedAt: CFAbsoluteTime = 0
    private var keystrokeHUDWaitingForKeyUp = false
    private var keystrokeHUDVisible = false
    private var keystrokeHUDCommitted = false

    private var spotlightRect: NSRect = .zero
    private var sidebarWidth: CGFloat = 222
    private var wholeWindowDimOpacity: Float = 0
    private var hasPresentedPath = false
    private var targetRowRect: NSRect?
    private var pointerVisible = false

    override init(frame: NSRect) {
        self.pointerHost = SidebarClickPointerNSView(frame: .zero)
        self.keystrokeHUDHost = KeystrokeHUDNSView(frame: .zero)
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        dimLayer.fillRule = .evenOdd
        dimLayer.fillColor = NSColor(calibratedRed: 0.02, green: 0.03, blue: 0.06, alpha: 0.58).cgColor // colour-allow: approved immersive onboarding studio palette
        layer?.addSublayer(dimLayer)

        wholeDimLayer.backgroundColor = NSColor(calibratedRed: 0.02, green: 0.03, blue: 0.06, alpha: 1.0).cgColor // colour-allow: approved immersive onboarding studio palette
        wholeDimLayer.opacity = 0
        layer?.addSublayer(wholeDimLayer)
        layer?.insertSublayer(newMessageSpotlight.rootLayer, above: wholeDimLayer)
        layer?.insertSublayer(nativeClickCursor.rootLayer, above: newMessageSpotlight.rootLayer)

        pointerHost.isHidden = true
        addSubview(pointerHost)

        keystrokeHUDHost.isHidden = false
        addSubview(keystrokeHUDHost)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func resetPathState() {
        hasPresentedPath = false; spotlightRect = .zero; wholeWindowDimOpacity = 0
        newMessageSpotlight.dismiss(animated: false); nativeClickCursor.dismiss(animated: false)
        keystrokeHUDHideTask?.cancel(); keystrokeHUDHideTask = nil
        keystrokeHUDWaitingForKeyUp = false; keystrokeHUDCommittedAt = 0; keystrokeHUDVisible = false; keystrokeHUDCommitted = false
        keystrokeHUDHost.setState(visible: false, popped: false, duration: 0)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        dimLayer.removeAllAnimations(); wholeDimLayer.removeAllAnimations(); wholeDimLayer.opacity = 0
        CATransaction.commit()
    }

    var isNewMessageSpotlightActive: Bool { newMessageSpotlight.isActive }
    func presentAndWaitNewMessageSpotlight(_ circle: NewMessageSpotlightCircle, onBloom: (@MainActor () -> Void)? = nil) async { await newMessageSpotlight.presentAndWait(circle: circle, in: bounds, onBloom: onBloom) }
    func dismissNewMessageSpotlight(animated: Bool) { newMessageSpotlight.dismiss(animated: animated) }
    func performSidebarPlusClick(at target: CGPoint, onMouseDown: @MainActor () -> Void) async { await nativeClickCursor.performClick(at: target, in: bounds, backingScale: window?.backingScaleFactor ?? 2, onMouseDown: onMouseDown) }
    func dismissNativeClickCursor() { nativeClickCursor.dismiss(animated: false) }

    override func layout() {
        super.layout()
        rebuildMaskPaths(animated: false)
        newMessageSpotlight.layout(in: bounds); nativeClickCursor.layout(in: bounds)
        positionSidebarPointer()
        positionKeystrokeHUD()
    }

    /// Live 0ms modifier preview as soon as the user holds `⌘`, `⇧ ⌘`, or `⌃` (matching Keycastr / Screen Studio).
    func updateKeystrokeModifierPreview(_ modifierKeys: String) {
        // Keep a just-committed shortcut visible briefly while the user finishes releasing its modifier keys.
        let sinceCommit = CFAbsoluteTimeGetCurrent() - keystrokeHUDCommittedAt
        if keystrokeHUDCommitted && sinceCommit < 0.34 {
            return
        }
        keystrokeHUDHideTask?.cancel()
        keystrokeHUDHideTask = nil
        keystrokeHUDWaitingForKeyUp = false
        positionKeystrokeHUD()
        let wasVisible = keystrokeHUDVisible
        keystrokeHUDCommitted = false
        keystrokeHUDHost.setContent(keys: modifierKeys, label: "")
        if !wasVisible {
            keystrokeHUDVisible = true
            let dur: CFTimeInterval = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.10
            keystrokeHUDHost.setState(visible: true, popped: false, duration: dur) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        }
    }

    /// Clears a modifier-only preview immediately when modifiers lift without pressing a shortcut key.
    func clearKeystrokeModifierPreview() {
        if keystrokeHUDCommitted {
            noteCommittedKeyReleased()
            return
        }
        guard keystrokeHUDVisible else { return }
        keystrokeHUDHideTask?.cancel()
        keystrokeHUDHideTask = nil
        keystrokeHUDVisible = false
        let dur: CFTimeInterval = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.13
        keystrokeHUDHost.setState(visible: false, popped: false, duration: dur) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
    }

    /// Hardware-synced instant shortcut confirmation (`⌘ D`, `⌘ L`, `⇧ ⌘ D`, `⌃ \``, `⇧ ⌘ U`):
    /// snaps onto screen on the exact `.keyDown` frame with a crisp tactile pop, holds until release
    /// plus a tight beat, then fades cleanly away.
    func flashKeystrokeHUD(keys: String, label: String, holdMs: Int = 560) {
        keystrokeHUDHideTask?.cancel()
        keystrokeHUDHideTask = nil
        positionKeystrokeHUD()
        keystrokeHUDCommittedAt = CFAbsoluteTimeGetCurrent()
        keystrokeHUDWaitingForKeyUp = (holdMs <= 600)
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        keystrokeHUDHost.setContent(keys: keys, label: label)
        keystrokeHUDCommitted = true
        keystrokeHUDVisible = true
        if reduced {
            keystrokeHUDHost.setState(visible: true, popped: false, duration: 0)
        } else {
            keystrokeHUDHost.setState(visible: true, popped: true, duration: 0.08) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            Task { [weak self] in
                await OnboardingClock.pause(milliseconds: 90)
                guard let self, self.keystrokeHUDVisible else { return }
                self.keystrokeHUDHost.setState(visible: true, popped: false, duration: 0.18) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            }
        }
        // Safety fade if triggered via click / automated demo (no `.keyUp`) or held down continuously.
        scheduleCommittedHUDFade(afterMs: holdMs)
    }

    func noteCommittedKeyReleased() {
        guard keystrokeHUDCommitted, keystrokeHUDWaitingForKeyUp else { return }
        keystrokeHUDWaitingForKeyUp = false
        // Tight post-release hold so the HUD tracks the user's actual press/release rhythm cleanly.
        scheduleCommittedHUDFade(afterMs: 360)
    }

    private func scheduleCommittedHUDFade(afterMs: Int) {
        keystrokeHUDHideTask?.cancel()
        keystrokeHUDHideTask = Task { [weak self] in
            await OnboardingClock.pause(milliseconds: afterMs)
            guard let self, !Task.isCancelled else { return }
            self.keystrokeHUDWaitingForKeyUp = false
            self.keystrokeHUDVisible = false
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                self.keystrokeHUDHost.setState(visible: false, popped: false, duration: 0)
                self.keystrokeHUDCommitted = false
            } else {
                self.keystrokeHUDHost.setState(visible: false, popped: false, duration: 0.18) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                await OnboardingClock.pause(milliseconds: 190)
                guard !Task.isCancelled, !self.keystrokeHUDVisible else { return }
                self.keystrokeHUDCommitted = false
            }
        }
    }

    func shakeSidebarRing() {
        pointerHost.triggerShake()
    }

    func update(
        spotlightRect: NSRect,
        sidebarWidth: CGFloat,
        wholeWindowDimOpacity: Float,
        instant: Bool,
        showSidebarPointer: Bool,
        sidebarNudged: Bool,
        targetRowRect: NSRect?
    ) {
        let changed = self.spotlightRect != spotlightRect
            || abs(self.wholeWindowDimOpacity - wholeWindowDimOpacity) > 0.001
        let isFirstPresentation = !hasPresentedPath || instant || self.spotlightRect == .zero
        self.spotlightRect = spotlightRect
        self.sidebarWidth = sidebarWidth
        self.wholeWindowDimOpacity = wholeWindowDimOpacity
        self.targetRowRect = targetRowRect
        self.pointerHost.setStyle(isActive: showSidebarPointer, isNudged: sidebarNudged)

        let shouldAnimate = !isFirstPresentation && changed && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        rebuildMaskPaths(animated: shouldAnimate)
        if bounds.width > 8 && bounds.height > 8 {
            hasPresentedPath = true
        }

        if showSidebarPointer != pointerVisible {
            pointerVisible = showSidebarPointer
            if showSidebarPointer {
                positionSidebarPointer(animated: false)
                if targetRowRect != nil {
                    pointerHost.alphaValue = 0
                    pointerHost.isHidden = false
                    NSAnimationContext.runAnimationGroup { ctx in // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                        ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.24 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                        pointerHost.animator().alphaValue = 1 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                    }
                } else {
                    pointerHost.isHidden = true
                }
            } else {
                pointerHost.isHidden = true
            }
        } else if showSidebarPointer {
            positionSidebarPointer(animated: true)
        }
    }

    func updateTargetRowRect(_ rect: NSRect, animated: Bool) {
        let wasNil = (targetRowRect == nil)
        if let current = targetRowRect,
           abs(current.minY - rect.minY) < 0.5,
           abs(current.height - rect.height) < 0.5 {
            return
        }
        targetRowRect = rect
        guard pointerVisible else { return }
        if wasNil {
            positionSidebarPointer(animated: false)
            pointerHost.alphaValue = 0
            pointerHost.isHidden = false
            NSAnimationContext.runAnimationGroup { ctx in // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.22 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                pointerHost.animator().alphaValue = 1 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            }
        } else {
            positionSidebarPointer(animated: animated)
        }
    }

    private func positionSidebarPointer(animated: Bool = false) {
        guard let row = targetRowRect, row.height > 8 else { return }
        // Span the full mask width so the bouncing pill + keycap never overflows and pushes
        // the `checkout-api` row highlight off the left edge of the sidebar.
        let totalWidth = max(bounds.width, sidebarWidth + 480)
        let highlightHeight = max(28, row.height)
        let frameHeight = max(64, highlightHeight + 28)
        let y = max(12, min(bounds.height - frameHeight - 12, row.midY - frameHeight * 0.5))
        let targetFrame = NSRect(x: 0, y: y, width: totalWidth, height: frameHeight)
        pointerHost.setMetrics(sidebarWidth: sidebarWidth, rowHeight: highlightHeight)
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                ctx.duration = 0.22 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                pointerHost.animator().frame = targetFrame // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            }
        } else {
            pointerHost.frame = targetFrame
        }
    }

    private func positionKeystrokeHUD() {
        guard bounds.width > 8, bounds.height > 8 else { return }
        let hostW: CGFloat = 460
        let hostH: CGFloat = 110
        let centerX = sidebarWidth + (bounds.width - sidebarWidth) * 0.5
        let x = max(8, min(bounds.width - hostW - 8, centerX - hostW * 0.5))
        let y: CGFloat = 44
        keystrokeHUDHost.frame = NSRect(x: x, y: y, width: hostW, height: hostH)
    }

    private func rebuildMaskPaths(animated: Bool) {
        let fullPath = CGMutablePath()
        fullPath.addRect(bounds)

        let cutout = spotlightRect.insetBy(dx: 2, dy: 2)
        let hasValidCutout = cutout.width > 8 && cutout.height > 8
        let fullWindowRevealed = cutout.width >= bounds.width - 8 && cutout.height >= bounds.height - 8

        if hasValidCutout && !fullWindowRevealed {
            let rounded = CGPath(roundedRect: cutout, cornerWidth: 10, cornerHeight: 10, transform: nil)
            fullPath.addPath(rounded)
        } else if fullWindowRevealed {
            fullPath.addRect(bounds) // even-odd cancels completely -> zero dim!
        }

        let prevDimPath = dimLayer.presentation()?.path ?? dimLayer.path
        let prevWholeDimOpacity = wholeDimLayer.presentation()?.opacity ?? wholeDimLayer.opacity

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimLayer.frame = bounds
        wholeDimLayer.frame = bounds

        if !animated {
            dimLayer.removeAllAnimations()
            wholeDimLayer.removeAllAnimations()
            dimLayer.path = fullPath
            wholeDimLayer.opacity = wholeWindowDimOpacity
            CATransaction.commit()
            return
        }

        if let fromDim = prevDimPath {
            let dimAnim = CABasicAnimation(keyPath: "path") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            dimAnim.fromValue = fromDim
            dimAnim.toValue = fullPath
            dimAnim.duration = 0.28 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            dimAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            dimLayer.add(dimAnim, forKey: "path")
        }
        dimLayer.path = fullPath

        if abs(prevWholeDimOpacity - wholeWindowDimOpacity) > 0.001 {
            let wdAnim = CABasicAnimation(keyPath: "opacity") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            wdAnim.fromValue = prevWholeDimOpacity
            wdAnim.toValue = wholeWindowDimOpacity
            wdAnim.duration = 0.26 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            wdAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            wholeDimLayer.add(wdAnim, forKey: "opacity")
        }
        wholeDimLayer.opacity = wholeWindowDimOpacity
        CATransaction.commit()
    }
}

/// Screen Studio / Keycastr-style transient white keystroke HUD (pure AppKit).
@MainActor
