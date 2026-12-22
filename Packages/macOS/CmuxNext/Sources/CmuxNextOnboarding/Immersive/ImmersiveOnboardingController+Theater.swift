import AppKit
import CmuxNextDesign
import QuartzCore

/// Theater Window geometry, window construction, and overlay stacking helpers extracted from
/// `ImmersiveOnboardingController`.
extension ImmersiveOnboardingController {
    func currentStageFrame() -> NSRect {
        theater.currentStageFrame(for: resolveLockedStageScreen(), fallback: backdropWindow?.frame)
    }

    func shiftCachedCoachmarkFrame(dx: CGFloat, dy: CGFloat) {
        guard lastCoachmarkFrame.width > 1 else { return }
        lastCoachmarkFrame.origin.x += dx
        lastCoachmarkFrame.origin.y += dy
    }

    func updateSafeInsetsAndShowcaseRect(stageFrame: NSRect) {
        let metrics = SplashStageGeometry.stageMetrics(stageFrame: stageFrame)
        state.safeTopInset = metrics.safeTop
        state.safeBottomInset = metrics.safeBottom
        state.safeLeftInset = 0
        state.safeRightInset = 0

        let appRect = metrics.showcaseAppRect
        let cssX = appRect.minX - stageFrame.minX
        let cssY = stageFrame.maxY - appRect.maxY
        state.showcaseCSSRect = CGRect(x: cssX, y: cssY, width: appRect.width, height: appRect.height)
        state.splashWindowCSSRect = metrics.splashWindowCSSRect
        state.refreshSplashSidebarMetrics()
        state.splashTabBarHeight = Metrics.tabStripHeight
    }

    func splashAppFrame(stageFrame: NSRect) -> NSRect {
        SplashStageGeometry.stageMetrics(stageFrame: stageFrame).splashWindowAppKitRect
    }

    func tourBandFrames(stageFrame: NSRect) -> (top: NSRect, app: NSRect, bottom: NSRect) {
        let m = SplashStageGeometry.stageMetrics(stageFrame: stageFrame)
        return (m.topBandRect, m.showcaseAppRect, m.bottomBandRect)
    }

    func personalizeAppFrame(stageFrame: NSRect) -> NSRect {
        SplashStageGeometry.personalizeAppRect(in: stageFrame)
    }

    func clipTheaterOverlayCorners(_ window: NSWindow) {
        guard let content = window.contentView else { return }
        content.wantsLayer = true
        content.layer?.cornerRadius = SplashStageGeometry.theaterCornerRadius
        content.layer?.cornerCurve = .continuous
        content.layer?.masksToBounds = true
    }

    func ensureBackdropVisible(_ backdrop: ImmersiveStageWindow, frame: NSRect) {
        if backdrop.frame != frame {
            backdrop.setLockedFrame(frame, display: false)
            backdrop.invalidateShadow()
        }
        if backdrop.level != StageLayer.backdrop {
            backdrop.level = StageLayer.backdrop
        }
        if backdrop.alphaValue < 0.99 {
            backdrop.alphaValue = 1
        }
        if shouldFloatAboveDock && !backdrop.isVisible && !backdrop.isMiniaturized {
            backdrop.invalidateShadow()
            backdrop.orderFront(nil)
        }
    }

    /// A delayed splash or layout pass may move focus within the tour only.
    var canRestoreTourFocus: Bool {
        guard shouldFloatAboveDock, backdropWindow?.isMiniaturized != true else { return false }
        return NSApp.keyWindow.map { isLockingWindow($0) } ?? true
    }

    func syncOnboardingFocusAndRing(stage: ImmersiveStage, beat: TourBeat) {
        guard canRestoreTourFocus else { return }
        if stage == .splash || stage == .tour || stage == .personalize {
            FocusRoute(.person, "immersive sync featured window key").makeKey(featuredAppWindow)
        }
    }

    func showOverlayAboveEverything(_ overlay: ImmersiveStageWindow, alpha: CGFloat = 1) {
        guard let backdrop = backdropWindow, !backdrop.isMiniaturized else { return }
        let clampedAlpha = max(0, min(1, alpha))
        if overlay.isVisible && overlay.parent === backdrop && abs(overlay.alphaValue - clampedAlpha) < 0.01 {
            theater.restackChildren(controller: self)
            if canRestoreTourFocus && overlay.acceptsKey && !overlay.isKeyWindow {
                FocusRoute(.person, "immersive overlay raise").makeKey(overlay)
                if let content = overlay.contentView {
                    FocusRoute(.person, "immersive overlay raise").moveKeyboard(in: overlay, to: content)
                }
            }
            return
        }
        overlay.level = StageLayer.overlay
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        overlay.animator().alphaValue = clampedAlpha // motion-allow: zero-duration snap cancels stale fade-out
        overlay.alphaValue = clampedAlpha
        NSAnimationContext.endGrouping()
        theater.attachChild(overlay, to: backdrop)
        theater.restackChildren(controller: self)
        if canRestoreTourFocus && overlay.acceptsKey {
            FocusRoute(.person, "immersive overlay show").makeKey(overlay)
            if let content = overlay.contentView {
                FocusRoute(.person, "immersive overlay show").moveKeyboard(in: overlay, to: content)
            }
        }
    }

    func makeStageWindow(
        frame: NSRect,
        acceptsKey: Bool,
        ignoresMouse: Bool,
        level: NSWindow.Level,
        isTheaterWindow: Bool = false
    ) -> ImmersiveStageWindow {
        let styleMask: NSWindow.StyleMask = isTheaterWindow ? [.borderless, .miniaturizable] : [.borderless]
        let window = ImmersiveStageWindow(
            contentRect: frame,
            styleMask: styleMask,
            backing: .buffered,
            defer: false,
            acceptsKey: acceptsKey,
            isTheaterWindow: isTheaterWindow
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = isTheaterWindow
        if isTheaterWindow { window.title = "cmux" }
        window.ignoresMouseEvents = ignoresMouse
        window.acceptsMouseMovedEvents = !ignoresMouse
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = isTheaterWindow
            ? OnboardingWindowLock.theaterCollectionBehavior
            : OnboardingWindowLock.collectionBehavior
        window.level = level
        window.appearance = NSAppearance(named: .darkAqua)
        window.onResignKey = { [weak self, weak window] in
            guard let window else { return }
            self?.handleWindowDidResignKey(window)
        }
        if !isTheaterWindow {
            window.onGeometryViolation = { [weak self] in
                self?.enforceFeaturedAppWindowLock(restack: false)
            }
        }
        return window
    }
}
