import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextWakeups
import QuartzCore

/// Coordinates window locking, multi-display geometry resilience, system-wake recovery, and
/// auxiliary dialog/panel focus hand-off guards for `ImmersiveOnboardingController`.
@MainActor
final class ImmersiveWindowLockCoordinator {
    weak var controller: ImmersiveOnboardingController?
    private let windowLockMonitor = OnboardingWindowLockMonitor()
    private var dialogObserverToken: UUID?

    func attach(_ controller: ImmersiveOnboardingController) {
        self.controller = controller
    }

    func startMonitoring() {
        stopMonitoring()
        dialogObserverToken = CmuxDialogCenter.shared.observe { [weak self] event in
            self?.handleSharedDialogEvent(event)
        }
        windowLockMonitor.start(
            onSpaceTransition: { [weak self] in self?.enforceFeaturedAppWindowLock(restack: true) },
            onSystemWake: { [weak self] in self?.handleSystemWake() }
        )
    }

    func stopMonitoring() {
        if let token = dialogObserverToken {
            CmuxDialogCenter.shared.stopObserving(token)
            dialogObserverToken = nil
        }
        windowLockMonitor.stop()
    }

    /// True while any modal window, sheet, open/save panel, cmux dialog (`CmuxDialogCenter` or
    /// private `OverlayHostPanel` modal such as Firefox primary password), floating dialog card,
    /// or file picker (`PalettePanel`) is open.
    func hasOpenAuxiliaryPanelOrDialog() -> Bool {
        guard let c = controller else { return false }
        if NSApp.modalWindow != nil || CmuxDialogCenter.shared.showsDialog { return true }
        if c.allStageWindows.contains(where: { $0.attachedSheet != nil }) || c.featuredAppWindow?.attachedSheet != nil {
            return true
        }
        for window in NSApp.windows where window.isVisible && window.alphaValue > 0.01 {
            if window is NSSavePanel { return true }
            if let overlayPanel = window as? OverlayHostPanel, overlayPanel.canBecomeKey { return true }
            if let floating = window as? CmuxFloatingDialogPanel, floating.hosted != nil { return true }
            if window.accessibilityIdentifier() == "cmux.commandPalette" { return true }
        }
        return false
    }

    /// Dismisses dialogs, pickers, and open panels tied to onboarding before teardown.
    func tearDownAuxiliaryUI(completed: Bool) {
        guard let c = controller else { return }
        if let overlay = c.overlayWindow {
            CmuxDialogCenter.shared.dismissAll(in: .window(overlay))
            for child in overlay.childWindows ?? [] where child.accessibilityIdentifier() == "cmux.commandPalette" {
                child.cancelOperation(nil)
                overlay.removeChildWindow(child)
                child.orderOut(nil)
            }
        }
        if !completed {
            for window in NSApp.windows where window.isVisible {
                if let panel = window as? NSSavePanel { panel.cancel(nil) }
            }
            c.state.model.importer.cancel()
        }
    }

    func resolveLockedStageScreen() -> NSScreen? {
        guard let c = controller else { return nil }
        if let locked = c.lockedStageScreen,
           NSScreen.screens.contains(where: { $0 === locked }) {
            c.lockedStageScreenFrame = locked.frame
            c.lockedStageScreenScale = locked.backingScaleFactor
            return locked
        }
        if let lockedFrame = c.lockedStageScreenFrame,
           let matched = NSScreen.screens.first(where: { $0.frame == lockedFrame }) {
            c.lockedStageScreen = matched
            c.lockedStageScreenScale = matched.backingScaleFactor
            return matched
        }
        let fallback = c.backdropWindow?.screen ?? c.featuredAppWindow?.screen ?? OnboardingScreen.preferred()
        c.lockedStageScreen = fallback
        c.lockedStageScreenFrame = fallback?.frame
        c.lockedStageScreenScale = fallback?.backingScaleFactor
        if let fallback, let saved = c.savedDesktopVisibleFrame, !fallback.frame.intersects(saved) {
            c.savedDesktopVisibleFrame = fallback.visibleFrame
        }
        return fallback
    }

    func initialDedicatedWindowFrame() -> NSRect? {
        guard let c = controller, c.isPresented, resolveLockedStageScreen() != nil else { return nil }
        let (stageFrame, notchTop) = c.stageGeometry()
        return c.tourBandFrames(screenFrame: stageFrame, notchTop: notchTop).app
    }

    func adoptDedicatedWindowBeforePresent(_ appWindow: NSWindow) -> Bool {
        guard let c = controller, c.isPresented else { return false }
        c.featuredAppWindow = appWindow
        lockFeaturedAppWindow(appWindow)
        if let target = initialDedicatedWindowFrame() {
            setLockedAppWindowFrame(target, on: appWindow)
        }
        appWindow.ignoresMouseEvents = true
        if c.state.stage == .splash {
            appWindow.alphaValue = 0
            c.opticalScaler.setTreeAlpha(0, window: appWindow)
        }
        if c.state.stage == .splash || c.state.stage == .tour || c.state.stage == .personalize {
            c.applyWindowLayout(stage: c.state.stage, beat: c.state.tourBeat)
        } else if let backdrop = c.backdropWindow {
            appWindow.alphaValue = 0
            c.opticalScaler.setTreeAlpha(0, window: appWindow)
            appWindow.order(.below, relativeTo: backdrop.windowNumber)
        }
        return true
    }

    func setLockedAppWindowFrame(
        _ frame: NSRect,
        on appWindow: NSWindow,
        animatedDuration: TimeInterval = 0,
        timing: CAMediaTimingFunction? = nil
    ) {
        guard let c = controller else { return }
        c.lockedAppWindowFrame = frame
        guard OnboardingWindowLock.frameDiffers(appWindow.frame, frame) else { return }
        if animatedDuration <= 0 {
            c.programmaticAppWindowFrameDepth += 1
            defer { c.programmaticAppWindowFrameDepth = max(0, c.programmaticAppWindowFrameDepth - 1) }
            appWindow.setFrame(frame, display: true)
            return
        }
        c.programmaticAppWindowFrameDepth += 1
        NSAnimationContext.runAnimationGroup({ ctx in // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            ctx.duration = animatedDuration
            if let timing { ctx.timingFunction = timing }
            appWindow.animator().setFrame(frame, display: true) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        }, completionHandler: { [weak self, weak c] in
            MainDelivery().run { [weak self, weak c] in
                guard let c else { return }
                c.programmaticAppWindowFrameDepth = max(0, c.programmaticAppWindowFrameDepth - 1)
                self?.enforceFeaturedAppWindowLock(restack: false)
            }
        })
    }

    func lockFeaturedAppWindow(_ appWindow: NSWindow) {
        guard let c = controller else { return }
        if c.savedAppWindowFrame == nil { c.savedAppWindowFrame = appWindow.frame }
        if c.savedAppWindowLevel == nil { c.savedAppWindowLevel = appWindow.level }
        if c.savedAppWindowMovable == nil { c.savedAppWindowMovable = appWindow.isMovable }
        if c.savedAppWindowMovableByBg == nil { c.savedAppWindowMovableByBg = appWindow.isMovableByWindowBackground }
        if c.savedAppWindowResizable == nil { c.savedAppWindowResizable = appWindow.styleMask.contains(.resizable) }
        if c.savedAppWindowCollectionBehavior == nil { c.savedAppWindowCollectionBehavior = appWindow.collectionBehavior }
        OnboardingWindowLock.applyStaticLock(to: appWindow)
        appWindow.styleMask.insert(.miniaturizable)
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            appWindow.standardWindowButton(kind)?.isHidden = false
            appWindow.standardWindowButton(kind)?.isEnabled = true
        }
    }

    func enforceFeaturedAppWindowLock(restack: Bool = false) {
        guard let c = controller,
              c.isPresented,
              !c.isProgrammaticallyUpdatingAppWindowFrame,
              !c.isAnimatingSplashExpansion,
              !c.isEnforcingWindowLock else { return }
        c.isEnforcingWindowLock = true
        defer { c.isEnforcingWindowLock = false }

        var needsRestack = restack
        let screen = resolveLockedStageScreen()
        // Windowed, the stage is the stage window's rect, and that window is the person's to move.
        let stageFrame: NSRect? = ImmersiveStageMode.current.isWindowed ? c.stageGeometry().frame : screen?.frame
        if let screenFrame = stageFrame {
            if let backdrop = c.backdropWindow, backdrop.locksGeometry, OnboardingWindowLock.frameDiffers(backdrop.lockedFrame, screenFrame) {
                backdrop.setLockedFrame(screenFrame, display: false); needsRestack = true
            }
            if let overlay = c.overlayWindow, OnboardingWindowLock.frameDiffers(overlay.lockedFrame, screenFrame) {
                overlay.setLockedFrame(screenFrame, display: false); needsRestack = true
            }
        }
        for stageWindow in c.allStageWindows where stageWindow.enforceLock() { needsRestack = true }

        if let appWindow = c.featuredAppWindow {
            if appWindow.isMiniaturized { appWindow.deminiaturize(nil); needsRestack = true }
            if appWindow.styleMask.contains(.fullScreen) {
                c.programmaticAppWindowFrameDepth += 1
                appWindow.toggleFullScreen(nil)
                c.programmaticAppWindowFrameDepth = max(0, c.programmaticAppWindowFrameDepth - 1)
                needsRestack = true
            }
            OnboardingWindowLock.applyStaticLock(to: appWindow)
            if let target = c.lockedAppWindowFrame, OnboardingWindowLock.frameDiffers(appWindow.frame, target) {
                setLockedAppWindowFrame(target, on: appWindow)
                needsRestack = true
                if c.state.stage == .splash, screen != nil {
                    let (splashStage, splashNotch) = c.stageGeometry()
                    let splashRect = c.splashAppFrame(screenFrame: splashStage, notchTop: splashNotch)
                    c.opticalScaler.applyTracked(window: appWindow, visualRect: splashRect, alpha: c.splashWindowRevealedAlpha)
                }
            }
        }

        guard needsRestack, let backdrop = c.backdropWindow, c.handoff.isIdle, backdrop.isOnActiveSpace else { return }
        let showsApp = c.state.stage == .splash || c.state.stage == .tour || c.state.stage == .personalize
        if c.shouldFloatAboveDock {
            backdrop.level = ImmersiveOnboardingController.StageLayer.backdrop
            backdrop.orderFrontRegardless()
        }
        if let appWindow = c.featuredAppWindow {
            if showsApp {
                if c.state.stage == .tour || c.state.stage == .personalize {
                    appWindow.alphaValue = 1
                    c.opticalScaler.setTreeAlpha(1, window: appWindow)
                }
                appWindow.level = c.shouldFloatAboveDock ? ImmersiveOnboardingController.StageLayer.app : .normal
                appWindow.order(.above, relativeTo: backdrop.windowNumber)
            } else {
                appWindow.order(.below, relativeTo: backdrop.windowNumber)
            }
        }
        guard c.shouldFloatAboveDock else { return }
        if let overlay = c.overlayWindow, overlay.isVisible {
            overlay.level = ImmersiveOnboardingController.StageLayer.overlay
            overlay.orderFrontRegardless()
        }
        if c.state.stage == .tour {
            for shieldWin in [c.inputShieldWindow, c.clickBlockerWindow, c.sidebarHeaderBlockerWindow, c.sidebarBottomBlockerWindow].compactMap(\.self) where shieldWin.isVisible {
                shieldWin.level = ImmersiveOnboardingController.StageLayer.shield
                shieldWin.orderFrontRegardless()
            }
            for hudWin in ([c.tourTopWindow, c.tourBottomWindow, c.coachmarkWindow, c.calculatorDemoWindow] as [NSWindow?]).compactMap(\.self) where hudWin.isVisible {
                hudWin.level = ImmersiveOnboardingController.StageLayer.tourHUD
                hudWin.orderFrontRegardless()
            }
        }
    }

    func handleScreenParametersChanged() {
        guard let c = controller, c.isPresented, c.handoff.stageScreenChanged() else { return }
        c.backdropContainerView?.invalidateBackdropCache()
        c.applyWindowLayout(stage: c.state.stage, beat: c.state.tourBeat)
        if c.state.stage == .splash { c.reapplySplashOpticalScale() }
    }

    func handleSystemWake() {
        guard let c = controller, c.isPresented else { return }
        c.isAppActive = NSApp.isActive
        if c.state.stage == .splash { c.reapplySplashOpticalScale() }
        guard !c.isAnimatingSplashExpansion else { return }
        if !c.isAppActive { c.handoff.appResigned(); return }
        guard c.backdropWindow?.isOnActiveSpace == true else { return }
        if c.handoff.isIdle && !hasOpenAuxiliaryPanelOrDialog() {
            if !c.handoff.refocused() { c.applyWindowLayout(stage: c.state.stage, beat: c.state.tourBeat) }
            enforceFeaturedAppWindowLock(restack: true)
        }
    }

    private func handleSharedDialogEvent(_ event: CmuxDialogCenter.Event) {
        guard let c = controller, c.isPresented else { return }
        switch event {
        case .opened:
            c.handoff.yieldForSharedDialog()
        case .answered:
            MainDelivery().run { [weak self, weak c] in
                guard let self, let c, c.isPresented, c.isAppActive, NSApp.isActive,
                      c.handoff.isIdle, !self.hasOpenAuxiliaryPanelOrDialog() else { return }
                if !c.handoff.refocused() { c.applyWindowLayout(stage: c.state.stage, beat: c.state.tourBeat) }
                c.ensureFeaturedWindowVisibleIfNeeded()
                self.restoreCardStageKeyFocusIfNeeded()
            }
        }
    }

    func handleAppDidUnhide() {
        guard let c = controller, c.isPresented else { return }
        c.isAppActive = NSApp.isActive
        if c.state.stage == .splash { c.reapplySplashOpticalScale() }
        guard !c.isAnimatingSplashExpansion, c.handoff.isIdle, !hasOpenAuxiliaryPanelOrDialog() else { return }
        if !c.handoff.refocused() { c.applyWindowLayout(stage: c.state.stage, beat: c.state.tourBeat) }
        c.ensureFeaturedWindowVisibleIfNeeded()
        restoreCardStageKeyFocusIfNeeded()
    }

    func handleWindowDidResignKey(_ resigned: NSWindow) {
        guard let c = controller, c.isPresented else { return }
        if let panel = NSApp.keyWindow as? NSPanel, !(panel is ImmersiveStageWindow) {
            let isAuxiliary = panel is NSSavePanel
                || panel is OverlayHostPanel
                || panel is CmuxFloatingDialogPanel
                || panel.accessibilityIdentifier() == "cmux.commandPalette"
            if isAuxiliary {
                if let overlay = c.overlayWindow, overlay.level.rawValue > NSWindow.Level.normal.rawValue {
                    let aboveOverlay = NSWindow.Level(rawValue: ImmersiveOnboardingController.StageLayer.overlay.rawValue + 1)
                    if panel.level.rawValue < aboveOverlay.rawValue {
                        panel.level = aboveOverlay
                        panel.orderFrontRegardless()
                    }
                }
                return
            }
        }
        guard c.handoff.isIdle, !hasOpenAuxiliaryPanelOrDialog(), c.isAppActive, NSApp.isActive,
              let appWindow = c.featuredAppWindow, resigned === appWindow,
              (c.state.stage == .splash || c.state.stage == .tour || c.state.stage == .personalize),
              NSApp.keyWindow !== appWindow else { return }
        FocusRoute(.system, "immersive onboarding keep featured window key").makeKey(appWindow)
    }

    func restoreCardStageKeyFocusIfNeeded() {
        guard let c = controller, c.isPresented, c.isAppActive, NSApp.isActive,
              c.handoff.isIdle, !hasOpenAuxiliaryPanelOrDialog(),
              let overlay = c.overlayWindow, overlay.isVisible, overlay.acceptsKey, !overlay.isKeyWindow else { return }
        let route = FocusRoute(.system, "immersive handoff restore card key")
        route.makeKey(overlay)
        if let content = overlay.contentView { route.moveKeyboard(in: overlay, to: content) }
    }

    func handleAppReopen() {
        guard let c = controller, c.isPresented else { return }
        if !c.handoff.isIdle, !c.handoff.isAwaitingExternalPrompt, !hasOpenAuxiliaryPanelOrDialog() {
            c.handoff.handoffReturn()
        }
        c.isAppActive = true
        FocusRoute(.person, "immersive onboarding reopen").activateApp()
        c.ensureFeaturedWindowVisibleIfNeeded()
    }

    func handleAppDidBecomeActive() {
        guard let c = controller, c.isPresented else { return }
        c.isAppActive = true
        guard !c.isAnimatingSplashExpansion, c.handoff.isIdle, !hasOpenAuxiliaryPanelOrDialog() else { return }
        if c.handoff.refocused() {
            c.ensureFeaturedWindowVisibleIfNeeded()
            return
        }
        c.applyWindowLayout(stage: c.state.stage, beat: c.state.tourBeat)
    }
}
