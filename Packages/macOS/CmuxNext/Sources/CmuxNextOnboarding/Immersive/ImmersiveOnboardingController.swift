public import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextPages
import CmuxNextWakeups
import Observation
import QuartzCore

/// Multi-window native AppKit coordinator for cmux's immersive onboarding.
///
/// Orchestrates:
/// - `backdropWindow`: edge-to-edge native atmospheric veil behind the real cmux window
/// - The REAL cmux `NSWindow`: seamlessly revealed as the Splash glass vessel expands onto its exact rect
/// - `inputShieldWindow`: clear click/typing guard over the real window on passive watch beats (Beat 1 & 3),
///   and over the non-sidebar content on Beat 4 so users stay focused on the exact guided action
/// - `overlayWindow` / `tourTopWindow` / `tourBottomWindow`: transparent Vite-HMR `PageWebView` surfaces
@MainActor
public final class ImmersiveOnboardingController {
    public let state: ImmersiveOnboardingState
    public private(set) var isPresented = false

    private weak var host: (any ImmersiveOnboardingHost)?
    private(set) weak var featuredAppWindow: NSWindow?
    private var savedAppWindowFrame: NSRect?
    /// The window had the person's own frame before the walk (an existing setup, or the walk opened again):
    /// exit puts that frame back, finished or not. Only a new person's first window opens at the walk's
    /// full or centered size. (Leo, 2026-12-07: the onboarding had overwritten his window sizing.)
    public var keepsAppWindowFrame = false
    private var savedDesktopVisibleFrame: NSRect?
    private(set) var savedAppWindowLevel: NSWindow.Level?
    private var savedAppWindowMovable: Bool?
    private var savedAppWindowMovableByBg: Bool?
    private var savedAppWindowResizable: Bool?
    private var savedAppWindowCollectionBehavior: NSWindow.CollectionBehavior?
    /// Screen and frame lock so Mission Control, Spaces, multi-monitor drags, external window
    /// managers (Rectangle/Magnet/Raycast), and macOS tiling shortcuts cannot displace onboarding.
    weak var lockedStageScreen: NSScreen?
    var lockedStageScreenFrame: NSRect?
    private var lockedAppWindowFrame: NSRect?
    private var isProgrammaticallyUpdatingAppWindowFrame = false
    private var isEnforcingWindowLock = false

    private(set) var backdropWindow: ImmersiveStageWindow?
    private var backdropContainerView: ImmersiveBackdropContainerView?
    private(set) var overlayWindow: ImmersiveStageWindow?
    private(set) var tourTopWindow: ImmersiveStageWindow?
    private(set) var tourBottomWindow: ImmersiveStageWindow?
    /// Visual-only (`ignoresMouseEvents = true`) spotlight dim veil & bouncing pointer overlay over `appRect`.
    private(set) var inputShieldWindow: ImmersiveStageWindow?
    /// Tightly framed (`ignoresMouseEvents = false`) click-blocker covering ONLY dimmed/locked regions so
    /// macOS WindowServer passes clicks straight through interactive cutouts (like the Beat 4 sidebar!).
    private(set) var clickBlockerWindow: ImmersiveStageWindow?
    /// Blocks the top chrome strip (Beat 2 browser tab strip / Beat 4 sidebar above `checkout-api`).
    private(set) var sidebarHeaderBlockerWindow: ImmersiveStageWindow?
    /// Blocks the bottom sidebar strip on Beat 4 (everything below `checkout-api`, including Search `🔍` & Account/Settings).
    private(set) var sidebarBottomBlockerWindow: ImmersiveStageWindow?
    private var lastBlockedNudgeTime: CFAbsoluteTime = 0
    /// Tracks the last Splash reveal alpha (`0` before crossfade, `1` once revealed) so focus
    /// changes (`handleAppDidBecomeActive`) or late preview-ready callbacks never reset the live
    /// cmux window back to `alpha = 0` on Splash.
    private var splashWindowRevealedAlpha: CGFloat = 0
    private var splashPresentStart: CFAbsoluteTime = 0
    private var splashTimingLines: [String] = []

    private func logSplashTiming(_ label: String) {
        let ms = splashPresentStart > 0 ? Int(round((CFAbsoluteTimeGetCurrent() - splashPresentStart) * 1000)) : 0
        splashTimingLines.append("\(label)=\(ms)ms")
        let payload = Data((splashTimingLines.joined(separator: " ") + "\n").utf8)
        Task.detached(priority: .utility) {
            _ = FileManager.checked.createFile(atPath: "/tmp/cmux-onboarding-splash.log", contents: payload)
        }
    }
    /// Tightly framed floating tooltip window for the Beat 2 browser omnibar coachmark (`cmux.com →`).
    private(set) var coachmarkWindow: ImmersiveStageWindow?
    private var coachmarkView: OmnibarCoachmarkCardNSView?
    private var isOmnibarTypedNonEmpty = false
    private var lastCoachmarkFrame: NSRect = .zero
    private var spotlightMaskView: OnboardingSpotlightMaskView?
    private var overlayPage: PageWebView?
    private var tourTopPage: PageWebView?
    private var tourBottomPage: PageWebView?
    private enum StageLayer {
        // Above macOS Dock (level 20) and Menu Bar (level 24) so the backdrop fills the screen edge-to-edge;
        // `ImmersiveStageHandoff` drops every window to `.normal` whenever another app, panel or alert takes over.
        static let backdrop = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        static let app      = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        static let shield   = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 3)
        static let tourHUD  = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 4)
        static let overlay  = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 5)
    }

    private var helperPanels: ComputerUseHelperPanels?
    private let calculatorDemo = OnboardingCalculatorDemoController()
    let opticalScaler: RealWindowOpticalScaler
    private var keyMonitor: Any?
    private var rightClickMonitor: Any?
    private(set) var isAppActive = true
    private var savedPresentationOptions: NSApplication.PresentationOptions?
    private final class BackdropFadeProxy: NSObject {
        weak var owner: ImmersiveOnboardingController?
        @objc func handleTick(_ link: CADisplayLink) {
            owner?.handleBackdropFadeTick(link)
        }
    }

    private var backdropFadeDisplayLink: CADisplayLink?
    private let backdropFadeProxy = BackdropFadeProxy()
    private var backdropFadeStartTime: CFTimeInterval = 0
    private var backdropFadeStartAlpha: CGFloat = 0
    private var hasReceivedSplashIntroMounted = false
    private var closeTask: Task<Void, Never>?
    private var beat4RowTrackTask: Task<Void, Never>?
    private var splashPointerTask: Task<Void, Never>?
    private var splashPrewarmFallbackTask: Task<Void, Never>?
    private var windowRecoveryTask: Task<Void, Never>?
    private var isAnimatingSplashExpansion = false
    private var isLanguageMenuOpen = false
    private var layoutGeneration: Int = 0

    /// Stay above the Dock and Menu Bar even if the user clicks another display; only yield
    /// floating level during Permissions, Pricing Wall or Cloud so System Settings or browser checkout can open in front.
    var shouldFloatAboveDock: Bool {
        handoff.isIdle && (isAppActive || (state.stage != .permissions && state.stage != .pricingWall && state.stage != .cloud))
    }
    /// Steps the stack aside for every hand-off to another app, panel or permission alert.
    let handoff = ImmersiveStageHandoff()

    public init(
        host: any ImmersiveOnboardingHost,
        opticalRegistry: OpticalScalerRegistry = OpticalScalerRegistry()
    ) {
        self.host = host
        self.opticalScaler = RealWindowOpticalScaler(registry: opticalRegistry)
        let model = host.makeOnboardingModel()
        self.state = ImmersiveOnboardingState(model: model, host: host)
        self.state.onStageChange = { [weak self] stage, beat in
            if stage == .splash {
                self?.splashWindowRevealedAlpha = 0
            }
            self?.applyWindowLayout(stage: stage, beat: beat)
        }
        self.state.onSpotlightRefresh = { [weak self] in
            self?.refreshSpotlightMask()
        }
        self.state.onNotificationRingShake = { [weak self] in
            self?.spotlightMaskView?.shakeSidebarRing()
        }
        self.state.onShortcutHUDFlash = { [weak self] keys, label, holdMs in
            self?.spotlightMaskView?.flashKeystrokeHUD(keys: keys, label: label, holdMs: holdMs)
        }
        self.state.onSplashIntroMounted = { [weak self] in
            guard let self else { return }
            self.hasReceivedSplashIntroMounted = true
            self.logSplashTiming("introMounted")
            if self.state.stage == .splash, let overlay = self.overlayWindow {
                // `SplashOpeningTerminalView` and `.imm-bb-intro-terminal` are pixel-identical `v74`
                // terminals, so snap `overlayWindow` to alpha 1 and hide the native backing view in
                // one single atomic transaction with zero 120ms lag.
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                overlay.alphaValue = 1
                self.backdropContainerView?.setOpeningTerminalVisible(false, animated: false)
                CATransaction.commit()
            } else {
                self.backdropContainerView?.setOpeningTerminalVisible(false, animated: false)
            }
        }
        self.state.onSplashTypingFinished = { [weak self] in
            guard let self, self.isPresented, self.state.stage == .splash else { return }
            self.logSplashTiming("typingDone")
            self.splashPrewarmFallbackTask?.cancel()
            self.splashPrewarmFallbackTask = nil
            self.state.prewarmSplashPreviewIfNeeded()
        }
        self.state.onSplashSettled = { [weak self] in
            guard let self, self.isPresented, self.state.stage == .splash else { return }
            self.logSplashTiming("settled")
            self.installTourPagesIfNeeded()
            self.backdropContainerView?.warmStaticAuroraIfNeeded()
            self.state.startPostSplashWarmupIfNeeded()
        }
        self.state.onSplashPreviewReady = { [weak self] in
            self?.logSplashTiming("realReady")
            self?.presentSplashStageIfReady()
        }
        self.state.onSplashWindowAlpha = { [weak self] alpha, durationMs in
            self?.animateSplashWindowAlpha(alpha: alpha, durationMs: durationMs)
        }
        self.state.onSplashSidebarAnimateSync = { [weak self] in
            self?.syncSplashSidebarAnimation()
        }
        self.state.onBeginSplashExpansion = { [weak self] in self?.prepareRealWindowBehindSplashExpansion() }
        self.state.onClickSidebarNewWorkspace = { [weak self] onMouseDown in
            guard let self, self.isPresented, self.state.stage == .tour, self.state.tourBeat == .chat, let mask = self.spotlightMaskView,
                  let metrics = self.host?.splashSidebarMetrics() ?? self.state.splashSidebarMetrics,
                  let target = NativeClickCursorOverlay.targetPoint(from: metrics, in: mask.bounds) else { return }
            await mask.performSidebarPlusClick(at: target, onMouseDown: onMouseDown)
        }
        self.state.onRunCalculatorDemo = { [weak self] in
            await self?.runCalculatorDemo() ?? false
        }
        self.state.onRequestClose = { [weak self] completed in
            self?.dismiss(completed: completed)
        }
        self.state.onOpenLanguageMenu = { [weak self] surface, rect in
            self?.showLanguageMenu(surface: surface, cssRect: rect)
        }
        self.state.onOnboardingLanguageChange = { [weak self] code in
            self?.applyOnboardingLanguageToStagePages(code)
        }
        host.onDedicatedWindowReady = { [weak self] in
            guard let self, self.isPresented, let appWindow = self.host?.realAppWindow(), self.featuredAppWindow !== appWindow else { return }
            self.featuredAppWindow = appWindow; self.lockFeaturedAppWindow(appWindow)
            if self.state.stage == .tour || self.state.stage == .personalize || self.state.stage == .splash { self.applyWindowLayout(stage: self.state.stage, beat: self.state.tourBeat) }
        }
        host.onNewMessageSpotlight = { [weak self] circle in
            guard let self, self.isPresented, self.state.stage == .tour, self.state.tourBeat == .jumpBack, self.state.isBeat4WorkspaceRevealed else { return }
            Task { [weak self] in // task-owner: transient Beat 4 spotlight wait; exits once spotlight hides.
                if let circle, let mask = self?.spotlightMaskView { await mask.presentAndWaitNewMessageSpotlight(circle) }
                guard let self, self.isPresented, self.state.stage == .tour, self.state.tourBeat == .jumpBack else { return }
                self.state.completeJumpBackSpotlight()
            }
        }
        handoff.attach(self)
    }

    public func present(
        startingAt stage: ImmersiveStage = .splash,
        beat: TourBeat = .chat,
        initialBackdropAlpha: Double = 1,
        savedPresentationOptions preCurtainOptions: NSApplication.PresentationOptions? = nil
    ) {
        if isPresented {
            state.goTo(stage: stage, beat: beat)
            return
        }
        isPresented = true
        hasReceivedSplashIntroMounted = false
        splashWindowRevealedAlpha = 0
        splashPresentStart = CFAbsoluteTimeGetCurrent()
        splashTimingLines = []
        logSplashTiming("present")
        // Boot CoreAudio + WAV samples strictly off `@MainActor` BEFORE AppKit/WebKit stage setup
        // so `AVAudioEngine` and the decoded WAV bank are already hot before Splash starts typing.
        state.sound.start()
        if stage == .splash {
            // Start hidden real-window + settings + workspace prep immediately at t = 0 while the
            // static native terminal shell is visible (before WebKit boots), so zero heavy MainActor
            // work collides with the domino cascade, sidebar slide, or hero expand animations.
            state.prewarmSplashPreviewIfNeeded()
        }
        closeTask?.cancel()
        closeTask = nil

        let appWindow = host?.realAppWindow()
        featuredAppWindow = appWindow
        if let appWindow {
            lockFeaturedAppWindow(appWindow)
        }

        let screen = OnboardingScreen.preferred() ?? appWindow?.screen
        lockedStageScreen = screen
        lockedStageScreenFrame = screen?.frame
        let screenFrame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let visibleFrame = screen?.visibleFrame ?? screenFrame
        let notchTop = SplashStageGeometry.notchTop(for: screen)
        if savedDesktopVisibleFrame == nil {
            savedDesktopVisibleFrame = visibleFrame
        }
        updateSafeInsetsAndShowcaseRect(screenFrame: screenFrame, notchTop: notchTop)

        // Backdrop absorbs stray clicks outside the showcase window (`ignoresMouse: false`) so users
        // never accidentally click through to apps behind cmux and lose focus during the Tour.
        // Order opaque backdrop + overlay front IMMEDIATELY on `.splash` (< 1s from launch) so the
        // `cmux welcome` intro plays on the backdrop while the real window prepares hidden at alpha 0.
        let clampedInitialAlpha = CGFloat(max(0.0, min(1.0, initialBackdropAlpha)))
        let backdrop = makeStageWindow(frame: screenFrame, acceptsKey: false, ignoresMouse: false, level: StageLayer.backdrop)
        backdrop.isOpaque = clampedInitialAlpha >= 0.99
        let studioDark = NSColor(srgbRed: 8.0 / 255.0, green: 9.0 / 255.0, blue: 14.0 / 255.0, alpha: 1) // colour-allow: approved immersive onboarding studio palette
        backdrop.backgroundColor = clampedInitialAlpha >= 0.99 ? studioDark : .clear
        let (terminalRect, terminalOptScale) = SplashStageGeometry.terminalMetrics(screenFrame: screenFrame, notchTop: notchTop)
        let backdropContainer = ImmersiveBackdropContainerView(
            frame: NSRect(origin: .zero, size: screenFrame.size),
            state: state,
            initialAuroraOpacity: stage == .splash ? 0 : 1,
            showOpeningTerminal: stage == .splash,
            terminalRectAppKit: terminalRect,
            opticalScale: terminalOptScale
        )
        backdrop.contentView = backdropContainer
        backdropContainerView = backdropContainer
        backdrop.alphaValue = stage == .splash ? clampedInitialAlpha : 0
        backdropWindow = backdrop

        let overlay = makeStageWindow(frame: screenFrame, acceptsKey: stage != .splash && stage != .personalize, ignoresMouse: false, level: StageLayer.overlay)
        overlayPage = installLivePage(surface: .overlay, in: overlay)
        // Keep `overlayWindow` at alpha 0.004 (< 1/255, visually invisible) instead of 0 on `.splash`
        // until `splashIntroMounted`, so macOS WindowServer never marks `WKWebView` as occluded or
        // throttles its initial paint and `requestAnimationFrame` loop!
        overlay.alphaValue = stage == .splash ? 0.004 : 0
        overlayWindow = overlay

        let (topRect, appRect, bottomRect) = tourBandFrames(screenFrame: screenFrame, notchTop: notchTop)
        let tourTop = makeStageWindow(frame: topRect, acceptsKey: false, ignoresMouse: false, level: StageLayer.tourHUD)
        tourTopWindow = tourTop

        let tourBottom = makeStageWindow(frame: bottomRect, acceptsKey: false, ignoresMouse: false, level: StageLayer.tourHUD)
        tourBottomWindow = tourBottom

        // On `.splash`, defer Tour HUD WKWebViews, SwiftUI coachmark, and helper panels until
        // `onSplashPreviewReady` fires so Splash boots solo with zero MainActor/WebContent contention.
        if stage != .splash {
            installTourPagesIfNeeded()
        }

        // Visual-only spotlight dim layer (ignoresMouseEvents = true -> guaranteed click-through on bright cutouts!)
        let shield = makeStageWindow(frame: appRect, acceptsKey: false, ignoresMouse: true, level: StageLayer.shield)
        let maskView = OnboardingSpotlightMaskView(frame: NSRect(origin: .zero, size: appRect.size))
        shield.contentView = maskView
        spotlightMaskView = maskView
        inputShieldWindow = shield

        // Separate click-blocker windows sized strictly to dimmed/locked regions (never overlapping clickable cutouts!)
        let blockedClickHandler: @MainActor () -> Void = { [weak self] in
            self?.handleBlockedClick()
        }
        let blocker = makeStageWindow(frame: appRect, acceptsKey: false, ignoresMouse: false, level: StageLayer.shield)
        let blockerView = ClickBlockerView(frame: NSRect(origin: .zero, size: appRect.size))
        blockerView.onBlockedClick = blockedClickHandler
        blocker.contentView = blockerView
        clickBlockerWindow = blocker

        let headerBlocker = makeStageWindow(frame: .zero, acceptsKey: false, ignoresMouse: false, level: StageLayer.shield)
        let headerBlockerView = ClickBlockerView(frame: .zero)
        headerBlockerView.onBlockedClick = blockedClickHandler
        headerBlocker.contentView = headerBlockerView
        sidebarHeaderBlockerWindow = headerBlocker

        let bottomBlocker = makeStageWindow(frame: .zero, acceptsKey: false, ignoresMouse: false, level: StageLayer.shield)
        let bottomBlockerView = ClickBlockerView(frame: .zero)
        bottomBlockerView.onBlockedClick = blockedClickHandler
        bottomBlocker.contentView = bottomBlockerView
        sidebarBottomBlockerWindow = bottomBlocker

        isAppActive = true
        if savedPresentationOptions == nil {
            savedPresentationOptions = preCurtainOptions ?? StagePresentation.personal(from: NSApp.presentationOptions)
        }
        host?.setOnboardingActionLock(active: true, allowedActionIDs: state.allowedOnboardingActionIDs) { [weak self] in
            self?.handleBlockedClick()
        }
        installKeyMonitor()
        installRightClickMonitor()
        FocusRoute(.person, "immersive onboarding present").activateApp()
        state.start(at: stage, beat: beat)

        // Keep `featuredAppWindow` key on `.splash` & `.personalize` so all three macOS traffic lights
        // (Red, Yellow, Green) stay vivid from frame 0 through Beat 1; `overlayPage` has
        // `acceptsFirstMouse = true`, so buttons respond on first click without stealing key status.
        if stage == .splash {
            backdrop.alphaValue = clampedInitialAlpha
            backdrop.displayIfNeeded()
            backdrop.orderFrontRegardless()
            overlay.acceptsKey = false
            showOverlayAboveEverything(overlay, alpha: hasReceivedSplashIntroMounted ? 1 : 0.004)
            FocusRoute(.person, "immersive splash window key").makeKey(featuredAppWindow)
            splashPrewarmFallbackTask?.cancel()
            splashPrewarmFallbackTask = Task { [weak self] in
                await OnboardingClock.pause(milliseconds: 2800)
                guard let self, !Task.isCancelled, self.isPresented, self.state.stage == .splash else { return }
                self.state.prewarmSplashPreviewIfNeeded()
            }
            if clampedInitialAlpha < 0.99 {
                // Start the smooth 180ms ease-out curtain fade on the next runloop turn so
                // synchronous `finishLaunching` work never swallows frames of the fade.
                AfterFrameCommit().run { [weak self] in
                    self?.startBackdropEaseOutFadeIn(from: clampedInitialAlpha, duration: 0.18) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                }
            }
            return
        } else if stage == .personalize {
            overlay.acceptsKey = false
            overlay.orderFrontRegardless()
            FocusRoute(.person, "immersive personalize window key").makeKey(featuredAppWindow)
            Task { [weak self] in
                await OnboardingClock.pause(milliseconds: 90)
                guard let self, self.isPresented, self.state.stage == .personalize else { return }
                FocusRoute(.person, "immersive personalize settle").activateApp()
                FocusRoute(.person, "immersive personalize settle").makeKey(self.featuredAppWindow)
            }
        } else if stage != .tour {
            overlay.acceptsKey = true
            FocusRoute(.person, "immersive stage overlay key").makeKey(overlay, front: true)
            if let content = overlay.contentView {
                FocusRoute(.person, "immersive stage overlay responder").moveKeyboard(in: overlay, to: content)
            }
            Task { [weak self, weak overlay] in
                await OnboardingClock.pause(milliseconds: 90)
                guard let self, self.isPresented, self.state.stage != .tour, self.state.stage != .splash, self.state.stage != .personalize, let overlay else { return }
                FocusRoute(.person, "immersive stage overlay settle").activateApp()
                FocusRoute(.person, "immersive stage overlay settle").makeKey(overlay, front: true)
                if let content = overlay.contentView {
                    FocusRoute(.person, "immersive stage overlay settle").moveKeyboard(in: overlay, to: content)
                }
            }
        }

        NSAnimationContext.runAnimationGroup { ctx in // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            ctx.duration = 0.36 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            backdrop.animator().alphaValue = 1 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            if stage != .tour {
                overlay.animator().alphaValue = 1 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            }
        }
    }

    public func dismiss(completed: Bool) {
        guard isPresented else { return }
        isPresented = false
        state.cancelInFlightWork()
        handoff.stop()
        backdropFadeDisplayLink?.invalidate()
        backdropFadeDisplayLink = nil
        beat4RowTrackTask?.cancel()
        beat4RowTrackTask = nil
        splashPointerTask?.cancel()
        splashPointerTask = nil
        splashPrewarmFallbackTask?.cancel()
        splashPrewarmFallbackTask = nil
        windowRecoveryTask?.cancel()
        windowRecoveryTask = nil
        opticalScaler.cancel(resetWindow: true)
        opticalScaler.reset(window: featuredAppWindow)
        if let appWindow = featuredAppWindow {
            appWindow.ignoresMouseEvents = false
            opticalScaler.setTreeAlpha(1, window: appWindow)
        }
        isAnimatingSplashExpansion = false
        host?.stopTourDemos()
        host?.setOnboardingActionLock(active: false, allowedActionIDs: [], onBlockedAction: nil)
        removeKeyMonitor()
        removeRightClickMonitor()
        helperPanels?.hidePanel()
        helperPanels = nil
        calculatorDemo.dismiss(animated: false)

        inputShieldWindow?.orderOut(nil)
        clickBlockerWindow?.orderOut(nil)
        sidebarHeaderBlockerWindow?.orderOut(nil)
        sidebarBottomBlockerWindow?.orderOut(nil)
        coachmarkWindow?.orderOut(nil)
        tourTopWindow?.orderOut(nil)
        tourBottomWindow?.orderOut(nil)

        let backdrop = backdropWindow
        let overlay = overlayWindow
        let fadeWindows = [backdropWindow, overlayWindow, tourTopWindow, tourBottomWindow, inputShieldWindow, clickBlockerWindow, sidebarHeaderBlockerWindow, sidebarBottomBlockerWindow, coachmarkWindow].compactMap(\.self)

        // Prepare the real window behind the opaque backdrop before fading out.
        closeTask?.cancel()
        closeTask = Task { [weak self] in
            guard let self else { return }

            let restoreOptions = self.savedPresentationOptions
                ?? StagePresentation.personal(from: NSApp.presentationOptions)
            NSApp.presentationOptions = restoreOptions
            self.savedPresentationOptions = nil

            let ownsDedicated = self.host?.ownsDedicatedOnboardingWindow == true
            if completed {
                UserDefaults.standard.set(true, forKey: "newTab.postOnboardingAgentsPending")
            }
            await self.host?.prepareWindowForOnboardingExit(completed: completed)

            if ownsDedicated {
                if let tempWin = self.featuredAppWindow {
                    self.opticalScaler.reset(window: tempWin)
                    tempWin.orderOut(nil)
                }
                self.featuredAppWindow = nil
                self.lockedAppWindowFrame = nil
                self.resetSavedAppWindowState()
            } else if let appWindow = self.featuredAppWindow ?? self.host?.realAppWindow() {
                self.featuredAppWindow = appWindow
                self.restoreAppWindow(appWindow, completed: completed, behind: backdrop)
            }

            if completed {
                self.host?.notifyPostOnboardingAgentsReady()
            }

            // Let macOS + WebViews finish laying out and painting the final New Tab
            // (including preloaded post-onboarding agents) while still covered by the
            // opaque backdrop so the reveal has zero pop-in or layout shift.
            await OnboardingClock.pause(milliseconds: completed ? 140 : 90)

            if let overlay, overlay.isVisible {
                overlay.ignoresMouseEvents = true
            }
            if let backdrop {
                backdrop.ignoresMouseEvents = true
            }

            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                NSAnimationContext.runAnimationGroup({ ctx in // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                    ctx.duration = completed ? 0.46 : 0.24 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                    for win in fadeWindows {
                        win.animator().alphaValue = 0 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                    }
                }, completionHandler: {
                    continuation.resume()
                })
            }

            for win in fadeWindows {
                win.orderOut(nil)
            }
            self.overlayPage?.close()
            self.tourTopPage?.close()
            self.tourBottomPage?.close()
            self.overlayPage = nil
            self.tourTopPage = nil
            self.tourBottomPage = nil
            self.backdropWindow = nil
            self.backdropContainerView = nil
            self.overlayWindow = nil
            self.tourTopWindow = nil
            self.tourBottomWindow = nil
            self.inputShieldWindow = nil
            self.clickBlockerWindow = nil
            self.sidebarHeaderBlockerWindow = nil
            self.sidebarBottomBlockerWindow = nil
            self.coachmarkWindow = nil
            self.coachmarkView = nil
            self.spotlightMaskView = nil

            if ownsDedicated {
                self.host?.restoreUserWindowAfterDedicatedExit()
                if completed {
                    self.host?.notifyPostOnboardingAgentsReady()
                }
            } else if let appWindow = self.featuredAppWindow {
                appWindow.alphaValue = 1
                FocusRoute(.person, "immersive onboarding exit restore").makeKey(appWindow, front: true)
                if appWindow.styleMask.contains(.miniaturizable) {
                    appWindow.standardWindowButton(.miniaturizeButton)?.isEnabled = true
                }
            }

            // Preserve the full `.finale` chord + concert-hall reverb ring-out when completed, even
            // after `onboardingDidFinish` releases `ImmersiveOnboardingController`.
            self.state.stop(preserveAudioRingOut: completed)
            self.host?.onboardingDidFinish(completed: completed)
            self.closeTask = nil
        }
    }

    // MARK: - Seamless One-Window Splash -> Real Window Expansion

    private func presentSplashStageIfReady() {
        guard isPresented,
              state.stage == .splash,
              !state.isExpandingFromSplash,
              let backdrop = backdropWindow,
              let overlay = overlayWindow else { return }
        let screen = resolveLockedStageScreen()
        let screenFrame = screen?.frame ?? backdrop.frame
        let notchTop = SplashStageGeometry.notchTop(for: screen)
        updateSafeInsetsAndShowcaseRect(screenFrame: screenFrame, notchTop: notchTop)
        let (_, showcaseAppRect, _) = tourBandFrames(screenFrame: screenFrame, notchTop: notchTop)
        let splashRect = splashAppFrame(screenFrame: screenFrame, notchTop: notchTop)

        if let appWindow = liveFeaturedAppWindow() {
            featuredAppWindow = appWindow
            lockFeaturedAppWindow(appWindow)
            if appWindow.isMiniaturized { appWindow.deminiaturize(nil) }
            appWindow.alphaValue = 1
            setLockedAppWindowFrame(showcaseAppRect, on: appWindow)
            appWindow.ignoresMouseEvents = true
            appWindow.level = shouldFloatAboveDock ? StageLayer.app : .normal
            appWindow.order(.above, relativeTo: backdrop.windowNumber)
            // Preserve `splashWindowRevealedAlpha` (`0` before reveal, `1` after) so late preview
            // completion never hides an already-revealed Splash window.
            opticalScaler.applyTracked(window: appWindow, visualRect: splashRect, alpha: splashWindowRevealedAlpha)
            if isAppActive && !appWindow.isKeyWindow {
                FocusRoute(.person, "immersive splash ready").makeKey(appWindow)
            }
        } else {
            recoverFeaturedAppWindowIfNeeded()
        }

        overlay.acceptsKey = false
        if shouldFloatAboveDock {
            showOverlayAboveEverything(overlay, alpha: hasReceivedSplashIntroMounted ? 1 : 0.004)
        }
    }

    private func syncSplashSidebarAnimation() {
        guard isPresented,
              state.stage == .splash,
              !state.isExpandingFromSplash,
              let backdrop = backdropWindow,
              let appWindow = featuredAppWindow ?? host?.realAppWindow() else { return }
        let screen = resolveLockedStageScreen()
        let screenFrame = screen?.frame ?? backdrop.frame
        let notchTop = SplashStageGeometry.notchTop(for: screen)
        let splashRect = splashAppFrame(screenFrame: screenFrame, notchTop: notchTop)
        opticalScaler.syncDuringNativeAnimation(window: appWindow, visualRect: splashRect, duration: 0.55) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
    }

    private func animateSplashWindowAlpha(alpha: Double, durationMs: Double) {
        guard isPresented,
              state.stage == .splash,
              !state.isExpandingFromSplash,
              let backdrop = backdropWindow,
              let appWindow = liveFeaturedAppWindow() else { return }
        featuredAppWindow = appWindow
        lockFeaturedAppWindow(appWindow)
        if appWindow.isMiniaturized { appWindow.deminiaturize(nil) }
        appWindow.alphaValue = 1
        let screen = resolveLockedStageScreen()
        let screenFrame = screen?.frame ?? backdrop.frame
        let notchTop = SplashStageGeometry.notchTop(for: screen)
        let (_, showcaseAppRect, _) = tourBandFrames(screenFrame: screenFrame, notchTop: notchTop)
        let splashRect = splashAppFrame(screenFrame: screenFrame, notchTop: notchTop)

        setLockedAppWindowFrame(showcaseAppRect, on: appWindow)
        appWindow.ignoresMouseEvents = true
        appWindow.level = shouldFloatAboveDock ? StageLayer.app : .normal
        appWindow.order(.above, relativeTo: backdrop.windowNumber)
        if isAppActive && !appWindow.isKeyWindow {
            FocusRoute(.person, "immersive featured app window key").makeKey(appWindow)
        }
        let clampedAlpha = CGFloat(max(0, min(1, alpha)))
        splashWindowRevealedAlpha = clampedAlpha
        if alpha >= 0.99 && durationMs >= 100 {
            opticalScaler.animateArrival(
                window: appWindow,
                to: splashRect,
                fromScale: 0.98,
                duration: max(0.25, durationMs / 1000.0) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            )
        } else {
            opticalScaler.applyTracked(window: appWindow, visualRect: splashRect, alpha: clampedAlpha)
        }
    }

    private func startBackdropEaseOutFadeIn(from startAlpha: CGFloat, duration: CFTimeInterval) {
        backdropFadeDisplayLink?.invalidate()
        backdropFadeDisplayLink = nil
        guard isPresented, let backdrop = backdropWindow else { return }
        backdropFadeProxy.owner = self
        backdropFadeStartAlpha = max(0, min(1, startAlpha))
        backdropFadeStartTime = 0
        backdrop.alphaValue = backdropFadeStartAlpha
        // wakeup-allow: finite 220ms backdrop curtain ease-out fade; invalidated at rawT >= 1.0
        let link = backdrop.displayLink(target: backdropFadeProxy, selector: #selector(BackdropFadeProxy.handleTick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        backdropFadeDisplayLink = link
    }

    private func handleBackdropFadeTick(_ link: CADisplayLink) {
        guard isPresented, let backdrop = backdropWindow else {
            backdropFadeDisplayLink?.invalidate()
            backdropFadeDisplayLink = nil
            return
        }
        if backdropFadeStartTime == 0 {
            backdropFadeStartTime = link.timestamp - 0.008
        }
        let rawT = max(0.0, min(1.0, (link.timestamp - backdropFadeStartTime) / 0.18))
        let eased = 1.0 - (1.0 - rawT) * (1.0 - rawT)
        backdrop.alphaValue = backdropFadeStartAlpha + (1.0 - backdropFadeStartAlpha) * CGFloat(eased)
        if rawT >= 1.0 {
            backdrop.alphaValue = 1
            backdrop.isOpaque = true
            backdrop.backgroundColor = NSColor(srgbRed: 8.0 / 255.0, green: 9.0 / 255.0, blue: 14.0 / 255.0, alpha: 1) // colour-allow: approved immersive onboarding studio palette
            backdropFadeDisplayLink?.invalidate()
            backdropFadeDisplayLink = nil
        }
    }

    private func installTourPagesIfNeeded() {
        if tourTopPage == nil, let tourTop = tourTopWindow {
            tourTopPage = installLivePage(surface: .tourTop, in: tourTop)
        }
        if tourBottomPage == nil, let tourBottom = tourBottomWindow {
            tourBottomPage = installLivePage(surface: .tourBottom, in: tourBottom)
        }
        if coachmarkWindow == nil {
            let anchor = overlayWindow?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let cmWin = makeStageWindow(frame: NSRect(x: anchor.midX, y: anchor.midY, width: 448, height: 126), acceptsKey: false, ignoresMouse: false, level: StageLayer.tourHUD)
            let cmView = OmnibarCoachmarkCardNSView(frame: NSRect(origin: .zero, size: NSSize(width: 448, height: 126))) { [weak self] in
                self?.state.triggerTourShortcut("visitWebsite")
            }
            cmWin.contentView = cmView
            coachmarkView = cmView
            coachmarkWindow = cmWin
        }
        if helperPanels == nil, let overlay = overlayWindow {
            helperPanels = ComputerUseHelperPanels(model: state.model.computerUse, window: overlay)
        }
    }

    private func prepareRealWindowBehindSplashExpansion() {
        installTourPagesIfNeeded()
        backdropContainerView?.warmStaticAuroraIfNeeded()
        state.startPostSplashWarmupIfNeeded()
        backdropContainerView?.setOpeningTerminalVisible(false, animated: false)
        splashPointerTask?.cancel()
        splashPointerTask = nil
        guard isPresented, let backdrop = backdropWindow, let overlay = overlayWindow else { return }
        let screen = resolveLockedStageScreen()
        let screenFrame = screen?.frame ?? backdrop.frame
        let notchTop = SplashStageGeometry.notchTop(for: screen)
        updateSafeInsetsAndShowcaseRect(screenFrame: screenFrame, notchTop: notchTop)
        let (topRect, showcaseAppRect, bottomRect) = tourBandFrames(screenFrame: screenFrame, notchTop: notchTop)
        let splashRect = splashAppFrame(screenFrame: screenFrame, notchTop: notchTop)

        isAnimatingSplashExpansion = true
        backdropContainerView?.setAuroraOpacity(0)

        let appWindow = liveFeaturedAppWindow()
        if let appWindow {
            featuredAppWindow = appWindow
            lockFeaturedAppWindow(appWindow)
            if appWindow.isMiniaturized { appWindow.deminiaturize(nil) }
            appWindow.alphaValue = 1
            setLockedAppWindowFrame(showcaseAppRect, on: appWindow)
            appWindow.ignoresMouseEvents = true
            appWindow.level = shouldFloatAboveDock ? StageLayer.app : .normal
            appWindow.order(.above, relativeTo: backdrop.windowNumber)
            if isAppActive && !appWindow.isKeyWindow {
                FocusRoute(.person, "immersive splash expansion key").makeKey(appWindow)
            }
        } else {
            recoverFeaturedAppWindowIfNeeded()
        }

        // Order `clickBlockerWindow` across the entire showcase window BEFORE scaling starts so
        // stray clicks during the 440ms expansion, `⌘ N` New Workspace creation, or Beat 1 typing
        // can never reach or interrupt the live cmux window.
        if let blocker = clickBlockerWindow, shouldFloatAboveDock {
            blocker.setFrame(showcaseAppRect, display: false)
            blocker.level = StageLayer.shield
            blocker.alphaValue = 1
            blocker.orderFrontRegardless()
        }

        // 1. Order Splash overlay chrome STRICTLY BELOW the scaling real window BEFORE the scale
        //    starts so zero overlay text (`cmux`, tagline, `Get Started`) ever draws over the window.
        let overlayWasVisible = overlay.isVisible
        if overlayWasVisible, let appWindow {
            overlay.level = appWindow.level
            overlay.order(.below, relativeTo: appWindow.windowNumber)
        }

        // 2. Pre-position AND pre-warm Beat 1 Top & Bottom HUDs at `alphaValue = 0.004` (< 1/255,
        //    visually invisible yet keeps WindowServer + WebKit GPU backing stores live before the
        //    120Hz `CADisplayLink` starts -> zero mid-scale wake-up drop!).
        let hudTop = shouldFloatAboveDock ? tourTopWindow : nil
        let hudBottom = shouldFloatAboveDock ? tourBottomWindow : nil
        if let tourTop = hudTop, let tourBottom = hudBottom {
            tourTop.setFrame(topRect, display: false)
            tourBottom.setFrame(bottomRect, display: false)
            tourTop.level = StageLayer.tourHUD
            tourBottom.level = StageLayer.tourHUD
            tourTop.alphaValue = 0.004
            tourBottom.alphaValue = 0.004
            tourTop.orderFrontRegardless()
            tourBottom.orderFrontRegardless()
        }

        // 3. Drive optical scale (`SLSSetWindowTransform` to identity), cached CGImage aurora layer
        //    opacity, SkyLight overlay fade-out, and Beat 1 HUD fade-in on one single 120Hz
        //    `CADisplayLink` with ZERO SwiftUI rebuilds and ZERO AppKit `NSWindow.alphaValue` flushes.
        let backdropContainer = backdropContainerView
        if let appWindow {
            var lastOverlayAlpha: CGFloat = overlayWasVisible ? overlay.alphaValue : 0
            var lastHudAlpha: CGFloat = 0.004
            opticalScaler.animate(
                window: appWindow,
                from: splashRect,
                to: showcaseAppRect,
                duration: 0.44, // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                onProgress: { [weak backdropContainer, weak overlay, weak hudTop, weak hudBottom] rawT, _ in
                    let auroraAlpha = CGFloat(0.5 - 0.5 * cos(.pi * rawT))
                    backdropContainer?.setAuroraOpacity(auroraAlpha)
                    if overlayWasVisible, let overlay {
                        let overlayU = min(1.0, rawT / 0.24)
                        let overlayAlpha = CGFloat(0.5 * (1.0 + cos(.pi * overlayU)))
                        if abs(lastOverlayAlpha - overlayAlpha) > 0.002 {
                            lastOverlayAlpha = overlayAlpha
                            RealWindowOpticalScaler.setWindowAlphaFast(overlayAlpha, window: overlay)
                        }
                    }
                    if let hudTop, let hudBottom {
                        let hudU = max(0.0, min(1.0, (rawT - 0.35) / 0.60))
                        let hudAlpha = CGFloat(0.004 + 0.996 * (0.5 - 0.5 * cos(.pi * hudU)))
                        if abs(lastHudAlpha - hudAlpha) > 0.002 {
                            lastHudAlpha = hudAlpha
                            RealWindowOpticalScaler.setWindowAlphaFast(hudAlpha, window: hudTop)
                            RealWindowOpticalScaler.setWindowAlphaFast(hudAlpha, window: hudBottom)
                        }
                    }
                },
                completion: { [weak self, weak backdropContainer, weak overlay, weak hudTop, weak hudBottom] in
                    backdropContainer?.setAuroraOpacity(1)
                    self?.state.splashBackdropAuroraProgress = 1
                    if overlayWasVisible {
                        overlay?.alphaValue = 0
                    }
                    hudTop?.alphaValue = 1
                    hudBottom?.alphaValue = 1
                    self?.state.completeSplashExpansion()
                }
            )
        }
    }

    private func reapplySplashOpticalScale() {
        opticalScaler.reapplyIfActive()
        Task { [weak self] in
            await OnboardingClock.pause(milliseconds: 260)
            guard let self, self.isPresented, self.state.stage == .splash, !self.state.isExpandingFromSplash else { return }
            self.opticalScaler.reapplyIfActive()
        }
    }

    // MARK: - Stage Window Choreography

    func applyWindowLayout(stage: ImmersiveStage, beat: TourBeat) {
        guard isPresented,
              let backdrop = backdropWindow,
              let overlay = overlayWindow,
              let tourTop = tourTopWindow,
              let tourBottom = tourBottomWindow,
              let shield = inputShieldWindow else { return }

        handoff.stageChanged(to: stage)
        layoutGeneration += 1
        let gen = layoutGeneration
        opticalScaler.cancel(resetWindow: true)
        opticalScaler.reset(window: featuredAppWindow)
        syncPresentationOptions(for: stage)
        syncSplashPointerTracking(for: stage)
        syncOnboardingActionLock(active: handoff.isIdle)

        let screen = resolveLockedStageScreen()
        let screenFrame = screen?.frame ?? backdrop.frame
        let notchTop = SplashStageGeometry.notchTop(for: screen)
        updateSafeInsetsAndShowcaseRect(screenFrame: screenFrame, notchTop: notchTop)
        let metrics = SplashStageGeometry.stageMetrics(screenFrame: screenFrame, notchTop: notchTop)
        backdropContainerView?.updateStageGeometry(
            winRectCSS: metrics.splashWindowCSSRect,
            terminalRectAppKit: metrics.terminalRectAppKit
        )
        let (topRect, showcaseAppRect, bottomRect) = (metrics.topBandRect, metrics.showcaseAppRect, metrics.bottomBandRect)

        if stage != .tour || beat != .browser {
            calculatorDemo.dismiss(animated: true)
        }

        backdropContainerView?.setAuroraOpacity(stage == .splash ? 0 : 1)
        if stage != .splash {
            backdropContainerView?.setOpeningTerminalVisible(false, animated: false)
        }
        if stage == .tour {
            installTourPagesIfNeeded()
        }

        switch stage {
        case .tour:
            ensureBackdropVisible(backdrop, frame: screenFrame)

            if let appWindow = liveFeaturedAppWindow() {
                featuredAppWindow = appWindow
                lockFeaturedAppWindow(appWindow)
                if appWindow.isMiniaturized { appWindow.deminiaturize(nil) }
                appWindow.alphaValue = 1
                // Beat 1 (`chat`) is a watch-only showcase (`⌘ N` -> New Workspace -> live typing ->
                // agent reply); ignore all mouse events on the real window so clicks cannot interrupt it.
                appWindow.ignoresMouseEvents = (beat == .chat)
                appWindow.level = shouldFloatAboveDock ? StageLayer.app : .normal
                appWindow.order(.above, relativeTo: backdrop.windowNumber)

                let alreadyAtTarget = abs(appWindow.frame.origin.x - showcaseAppRect.origin.x) < 2
                    && abs(appWindow.frame.origin.y - showcaseAppRect.origin.y) < 2
                    && abs(appWindow.frame.width - showcaseAppRect.width) < 2
                    && abs(appWindow.frame.height - showcaseAppRect.height) < 2
                if alreadyAtTarget || isAnimatingSplashExpansion {
                    lockedAppWindowFrame = showcaseAppRect
                    opticalScaler.setTreeAlpha(1, window: appWindow)
                    if isAppActive {
                        FocusRoute(.person, "immersive tour window key").makeKey(appWindow)
                    }
                } else {
                    opticalScaler.setTreeAlpha(1, window: appWindow)
                    setLockedAppWindowFrame(
                        showcaseAppRect,
                        on: appWindow,
                        animatedDuration: 0.32,
                        timing: CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                    )
                }
            } else {
                recoverFeaturedAppWindowIfNeeded()
            }

            // When landing from Splash's pure scale-up, cut straight (`0ms`, zero crossfade) onto
            // the pre-warmed real cmux window right as `⌘ N | New Workspace` fires.
            if overlay.isVisible {
                if isAnimatingSplashExpansion {
                    isAnimatingSplashExpansion = false
                    overlay.alphaValue = 0
                    overlay.orderOut(nil)
                } else {
                    NSAnimationContext.runAnimationGroup({ ctx in // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                        ctx.duration = 0.16 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                        ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                        overlay.animator().alphaValue = 0 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                    }, completionHandler: { [weak self] in
                        MainDelivery().run { [weak self] in
                            guard let self, self.layoutGeneration == gen, self.state.stage == .tour else { return }
                            self.overlayWindow?.orderOut(nil)
                        }
                    })
                }
            } else {
                isAnimatingSplashExpansion = false
            }

            // Input guard: protect watch-only beats from accidental typing/clicks while keeping
            // Beat 2 (Shortcuts) 100% open and Beat 4 (Jump Back) open specifically over the sidebar.
            configureInputShield(shield: shield, beat: beat, appRect: showcaseAppRect)

            let hudWasHidden = !tourTop.isVisible || !tourBottom.isVisible
            tourTop.setFrame(topRect, display: true)
            tourBottom.setFrame(bottomRect, display: true)
            tourTop.level = shouldFloatAboveDock ? StageLayer.tourHUD : .normal
            tourBottom.level = shouldFloatAboveDock ? StageLayer.tourHUD : .normal
            if shouldFloatAboveDock {
                if hudWasHidden {
                    tourTop.alphaValue = 0
                    tourBottom.alphaValue = 0
                    tourTop.orderFrontRegardless()
                    tourBottom.orderFrontRegardless()
                    NSAnimationContext.runAnimationGroup { ctx in // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                        ctx.duration = 0.16 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                        tourTop.animator().alphaValue = 1 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                        tourBottom.animator().alphaValue = 1 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                    }
                } else {
                    tourTop.alphaValue = 1
                    tourBottom.alphaValue = 1
                    tourTop.orderFrontRegardless()
                    tourBottom.orderFrontRegardless()
                }
                syncOnboardingFocusAndRing(stage: .tour, beat: beat)
            }

        case .personalize:
            isAnimatingSplashExpansion = false
            beat4RowTrackTask?.cancel()
            beat4RowTrackTask = nil
            shield.orderOut(nil)
            spotlightMaskView?.resetPathState()
            clickBlockerWindow?.orderOut(nil)
            sidebarHeaderBlockerWindow?.orderOut(nil)
            sidebarBottomBlockerWindow?.orderOut(nil)
            coachmarkWindow?.orderOut(nil)
            tourTop.orderOut(nil)
            tourBottom.orderOut(nil)
            ensureBackdropVisible(backdrop, frame: screenFrame)

            if let appWindow = liveFeaturedAppWindow() {
                featuredAppWindow = appWindow
                lockFeaturedAppWindow(appWindow)
                if appWindow.isMiniaturized { appWindow.deminiaturize(nil) }
                appWindow.alphaValue = 1
                appWindow.ignoresMouseEvents = false
                opticalScaler.setTreeAlpha(1, window: appWindow)
                appWindow.level = shouldFloatAboveDock ? StageLayer.app : .normal
                appWindow.order(.above, relativeTo: backdrop.windowNumber)
                let previewRect = personalizeAppFrame(screenFrame: screenFrame, notchTop: notchTop)
                setLockedAppWindowFrame(
                    previewRect,
                    on: appWindow,
                    animatedDuration: 0.40,
                    timing: CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                )
            } else {
                recoverFeaturedAppWindowIfNeeded()
            }

            overlay.acceptsKey = false
            overlay.setFrame(screenFrame, display: false)
            if shouldFloatAboveDock {
                showOverlayAboveEverything(overlay)
            }
            syncOnboardingFocusAndRing(stage: .personalize, beat: beat)

        case .splash:
            isAnimatingSplashExpansion = false
            beat4RowTrackTask?.cancel()
            beat4RowTrackTask = nil
            shield.orderOut(nil)
            spotlightMaskView?.resetPathState()
            clickBlockerWindow?.orderOut(nil)
            sidebarHeaderBlockerWindow?.orderOut(nil)
            sidebarBottomBlockerWindow?.orderOut(nil)
            coachmarkWindow?.orderOut(nil)
            tourTop.orderOut(nil)
            tourBottom.orderOut(nil)

            // One real window, no image, no swap, < 1s time-to-first-frame:
            // Order studio backdrop + overlay front IMMEDIATELY so the designed opening icon and
            // `cmux welcome` intro play while `featuredAppWindow` prepares hidden at `alpha = 0`.
            // Preserve `backdrop.alphaValue` if a 220ms ease-out launch curtain fade is pending.
            if backdropFadeDisplayLink == nil && backdrop.alphaValue >= 0.99 {
                ensureBackdropVisible(backdrop, frame: screenFrame)
            } else {
                if backdrop.frame != screenFrame { backdrop.setFrame(screenFrame, display: false) }
                backdrop.level = shouldFloatAboveDock ? StageLayer.backdrop : .normal
                if shouldFloatAboveDock { backdrop.orderFrontRegardless() }
            }
            let splashRect = splashAppFrame(screenFrame: screenFrame, notchTop: notchTop)
            if let appWindow = liveFeaturedAppWindow() {
                featuredAppWindow = appWindow
                lockFeaturedAppWindow(appWindow)
                if appWindow.isMiniaturized { appWindow.deminiaturize(nil) }
                setLockedAppWindowFrame(showcaseAppRect, on: appWindow)
                appWindow.ignoresMouseEvents = true
                appWindow.level = shouldFloatAboveDock ? StageLayer.app : .normal
                appWindow.order(.above, relativeTo: backdrop.windowNumber)
                opticalScaler.applyTracked(window: appWindow, visualRect: splashRect, alpha: splashWindowRevealedAlpha)
            }

            overlay.acceptsKey = false
            if overlay.frame != screenFrame {
                overlay.setFrame(screenFrame, display: false)
            }
            if shouldFloatAboveDock {
                showOverlayAboveEverything(overlay, alpha: hasReceivedSplashIntroMounted ? 1 : 0.004)
            }
            syncOnboardingFocusAndRing(stage: .splash, beat: beat)

        case .agents, .permissions, .mobileQR, .importData, .pricingWall, .cloud, .welcomeCard:
            isAnimatingSplashExpansion = false
            beat4RowTrackTask?.cancel()
            beat4RowTrackTask = nil
            shield.orderOut(nil)
            spotlightMaskView?.resetPathState()
            clickBlockerWindow?.orderOut(nil)
            sidebarHeaderBlockerWindow?.orderOut(nil)
            sidebarBottomBlockerWindow?.orderOut(nil)
            coachmarkWindow?.orderOut(nil)
            tourTop.orderOut(nil)
            tourBottom.orderOut(nil)

            if let appWindow = featuredAppWindow {
                appWindow.ignoresMouseEvents = false
                opticalScaler.setTreeAlpha(0, window: appWindow)
                appWindow.level = savedAppWindowLevel ?? .normal
            }

            ensureBackdropVisible(backdrop, frame: screenFrame)
            if let appWindow = featuredAppWindow {
                appWindow.order(.below, relativeTo: backdrop.windowNumber)
            }
            overlay.acceptsKey = true
            if overlay.frame != screenFrame {
                overlay.setFrame(screenFrame, display: false)
            }
            if shouldFloatAboveDock {
                showOverlayAboveEverything(overlay)
            }
            syncOnboardingFocusAndRing(stage: stage, beat: beat)
        }
    }

    func syncOnboardingActionLock(active: Bool) {
        if active {
            host?.setOnboardingActionLock(active: true, allowedActionIDs: state.allowedOnboardingActionIDs) { [weak self] in
                self?.handleBlockedClick()
            }
        } else {
            host?.setOnboardingActionLock(active: false, allowedActionIDs: [], onBlockedAction: nil)
        }
    }

    func syncPresentationOptions(for stage: ImmersiveStage) {
        let target = StagePresentation.target(stageInFront: isAppActive && handoff.isIdle, saved: savedPresentationOptions, current: NSApp.presentationOptions)
        if NSApp.presentationOptions != target {
            NSApp.presentationOptions = target
        }
    }

    /// Streams live AppKit `NSEvent.mouseLocation` into the overlay WebView at 60Hz whenever the cursor
    /// moves on Splash or Welcome Card, so Liquid Glass tiles and the holographic Welcome Card respond
    /// immediately from frame 0 even before clicking or when another window/display had focus.
    private func syncSplashPointerTracking(for stage: ImmersiveStage) {
        splashPointerTask?.cancel()
        splashPointerTask = nil
        guard isPresented, stage == .splash || stage == .welcomeCard else { return }
        let targetStage = stage
        let jsHandler = (stage == .splash) ? "__cmuxSplashPointer" : "__cmuxCardPointer"

        splashPointerTask = Task { [weak self] in
            var lastX: Double = .nan
            var lastY: Double = .nan
            var lastInside = false
            var tick = 0
            while let self, self.isPresented, self.state.stage == targetStage, !self.state.isExpandingFromSplash, !Task.isCancelled {
                if targetStage == .splash && !self.state.isSplashRealWindowReady {
                    await OnboardingClock.pause(milliseconds: 80)
                    continue
                }
                if let overlay = self.overlayWindow, let page = self.overlayPage {
                    let frame = overlay.frame
                    let loc = NSEvent.mouseLocation
                    let inside = frame.contains(loc)
                    let cssX = Double(loc.x - frame.minX)
                    let cssY = Double(frame.maxY - loc.y)
                    let moved = lastX.isNaN || abs(cssX - lastX) >= 0.4 || abs(cssY - lastY) >= 0.4 || inside != lastInside
                    // Also re-seed a few early ticks so the WebView receives the initial cursor position right after mount.
                    let earlySeed = (tick == 0 || tick == 10 || tick == 24)
                    if moved || earlySeed {
                        lastX = cssX
                        lastY = cssY
                        lastInside = inside
                        let xStr = String(format: "%.1f", cssX)
                        let yStr = String(format: "%.1f", cssY)
                        page.evaluate("window.\(jsHandler) && window.\(jsHandler)(\(xStr), \(yStr), \(inside ? "true" : "false"));")
                    }
                }
                tick += 1
                await OnboardingClock.pause(milliseconds: 33)
            }
        }
    }

    private func ensureBackdropVisible(_ backdrop: ImmersiveStageWindow, frame: NSRect) {
        let targetLevel = shouldFloatAboveDock ? StageLayer.backdrop : .normal
        if backdrop.frame != frame {
            backdrop.setFrame(frame, display: false)
        }
        if backdrop.level != targetLevel {
            backdrop.level = targetLevel
        }
        if backdrop.alphaValue < 0.99 {
            backdrop.alphaValue = 1
        }
        if shouldFloatAboveDock && !backdrop.isVisible {
            backdrop.orderFrontRegardless()
        }
    }

    /// Keeps the real cmux `NSWindow` key throughout Splash, Tour & Personalize so its macOS
    /// traffic lights keep one vivid colour from frame 0 through Beat 1, while our local key monitor
    /// still intercepts Return/shortcuts cleanly on every stage.
    private func syncOnboardingFocusAndRing(stage: ImmersiveStage, beat: TourBeat) {
        guard isAppActive, handoff.isIdle else { return }
        if stage == .splash || stage == .tour || stage == .personalize {
            FocusRoute(.person, "immersive sync featured window key").makeKey(featuredAppWindow)
        }
    }

    private func showOverlayAboveEverything(_ overlay: ImmersiveStageWindow, alpha: CGFloat = 1) {
        let clampedAlpha = max(0, min(1, alpha))
        if overlay.isVisible && overlay.level == StageLayer.overlay && abs(overlay.alphaValue - clampedAlpha) < 0.01 {
            if isAppActive && overlay.acceptsKey && !overlay.isKeyWindow {
                FocusRoute(.person, "immersive overlay raise").activateApp()
                FocusRoute(.person, "immersive overlay raise").makeKey(overlay, front: true)
                if let content = overlay.contentView {
                    FocusRoute(.person, "immersive overlay raise").moveKeyboard(in: overlay, to: content)
                }
            }
            return
        }
        overlay.level = StageLayer.overlay
        // Cancel any in-flight fade-out animation cleanly before ordering front.
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        overlay.animator().alphaValue = clampedAlpha // motion-allow: zero-duration snap cancels stale fade-out
        overlay.alphaValue = clampedAlpha
        NSAnimationContext.endGrouping()
        overlay.orderFrontRegardless()
        if isAppActive {
            FocusRoute(.person, "immersive overlay show").activateApp()
            if overlay.acceptsKey {
                FocusRoute(.person, "immersive overlay show").makeKey(overlay, front: true)
                if let content = overlay.contentView {
                    FocusRoute(.person, "immersive overlay show").moveKeyboard(in: overlay, to: content)
                }
            }
        }
    }

    private func refreshSpotlightMask() {
        guard isPresented, state.stage == .tour,
              let backdrop = backdropWindow,
              let shield = inputShieldWindow else { return }
        // Re-sync per-step ActionRegistry lock AND pane focus/focus-ring immediately whenever Beat 2 advances.
        host?.setOnboardingActionLock(active: true, allowedActionIDs: state.allowedOnboardingActionIDs) { [weak self] in
            self?.handleBlockedClick()
        }
        syncOnboardingFocusAndRing(stage: state.stage, beat: state.tourBeat)
        let screen = resolveLockedStageScreen()
        let screenFrame = screen?.frame ?? backdrop.frame
        let notchTop = SplashStageGeometry.notchTop(for: screen)
        let (_, showcaseAppRect, _) = tourBandFrames(screenFrame: screenFrame, notchTop: notchTop)
        configureInputShield(shield: shield, beat: state.tourBeat, appRect: showcaseAppRect)
    }

    private func configureInputShield(shield: ImmersiveStageWindow, beat: TourBeat, appRect: NSRect) {
        let shieldWasVisible = shield.isVisible
        shield.setFrame(appRect, display: false)
        shield.alphaValue = 1
        shield.level = shouldFloatAboveDock ? StageLayer.shield : .normal

        guard let mask = spotlightMaskView else {
            if shouldFloatAboveDock { shield.orderFrontRegardless() }
            return
        }
        let size = appRect.size
        let sidebarW = max(180, min(size.width * 0.32, host?.sidebarWidth() ?? 222))
        let contentX = sidebarW
        let contentW = max(0, size.width - sidebarW)
        let rightHalfX = contentX + contentW * 0.5
        let rightHalfW = max(0, size.width - rightHalfX)

        var spotlightRect = NSRect(origin: .zero, size: size)
        var blockedScreenRect: NSRect? = appRect
        var showOmnibarCoachmark = false
        var showSidebarPointer = false
        var wholeWindowDimOpacity: Float = 0
        let coachmarkAnchorX = rightHalfX + rightHalfW * 0.5
        let coachmarkNudged = (state.nudgeMessage != nil && state.nextRequiredShortcutID == "visitWebsite")
        let sidebarNudged = (state.nudgeMessage != nil && beat == .jumpBack && !state.isBeat4WorkspaceRevealed)

        switch beat {
        case .chat:
            // Keep the full window (including sidebar & vivid red/yellow/green traffic lights)
            // 100% bright with zero dim veil while click-locking the ENTIRE app window so no stray
            // click can interrupt New Workspace creation, composer typing, or the agent reply.
            spotlightRect = NSRect(origin: .zero, size: size)
            blockedScreenRect = appRect

        case .shortcuts:
            // Keep the full workspace bright (zero dim over the panes or traffic lights); executing
            // any shortcut flashes the transient Screen Studio keystroke HUD on screen.
            spotlightRect = NSRect(origin: .zero, size: size)
            switch state.nextRequiredShortcutID {
            case "splitRight":
                blockedScreenRect = appRect
                wholeWindowDimOpacity = 0
            case "focusLocation":
                blockedScreenRect = appRect
                wholeWindowDimOpacity = 0
            case "visitWebsite":
                blockedScreenRect = NSRect(x: appRect.minX, y: appRect.minY, width: rightHalfX, height: appRect.height)
                showOmnibarCoachmark = true
                wholeWindowDimOpacity = 0
            case "splitDown", "newSurface":
                blockedScreenRect = appRect
                wholeWindowDimOpacity = 0
            default:
                // All steps complete: keep full 3-pane workspace bright and lock the entire app window
                // so the user cannot click or type in the omnibar, chat, or terminal before pressing Continue / Enter.
                blockedScreenRect = appRect
                wholeWindowDimOpacity = 0
            }

        case .browser:
            // Keep both the left Agent Chat AND the right workspace area (built-in browser for Browser Use
            // followed by the floating macOS Calculator for Computer Use) bright side by side while dimming sidebar.
            spotlightRect = NSRect(x: contentX, y: 0, width: contentW, height: size.height)
            blockedScreenRect = appRect

        case .jumpBack:
            if state.isBeat4WorkspaceRevealed {
                // Once clicked, reveal the entire finished workspace cleanly and unlock sidebar
                // so the user can freely explore `checkout-api` or click back to `webapp`.
                spotlightRect = NSRect(origin: .zero, size: size)
                blockedScreenRect = nil
            } else {
                // Spotlight ONLY the left sidebar: clickBlocker covers ONLY x >= sidebarW so the
                // left sidebar has ZERO mouse-blocking window over it -> instant 1st-click native response!
                spotlightRect = NSRect(x: 0, y: 0, width: sidebarW, height: size.height)
                blockedScreenRect = NSRect(
                    x: appRect.minX + sidebarW,
                    y: appRect.minY,
                    width: max(0, appRect.width - sidebarW),
                    height: appRect.height
                )
                showSidebarPointer = true
            }
        }

        // Update click-blocker window strictly over the blocked region (never covering interactive cutouts!)
        let shieldLevel = shouldFloatAboveDock ? StageLayer.shield : .normal
        if let blocker = clickBlockerWindow {
            if let rect = blockedScreenRect, rect.width > 1, rect.height > 1 {
                blocker.setFrame(rect, display: false)
                blocker.level = shieldLevel
                blocker.alphaValue = 1
                if shouldFloatAboveDock { blocker.orderFrontRegardless() }
            } else {
                blocker.orderOut(nil)
            }
        }

        // Update visual-only spotlight dim veil + Beat 4 bouncing `← Click checkout-api` pointer
        let targetRowRect = showSidebarPointer ? host?.beat4TargetRowRectInWindow() : nil

        // Secondary chrome & footer blockers:
        // - Beat 2 Step 3 / Complete: block top 40 pt tab strip over interactive panes so users can't hit tab `×` or `⋯`.
        // - Beat 4 (!complete): isolate ONLY the exact `checkout-api` row! Everything above (traffic lights, `+`, `Chief`)
        //   AND everything below (`webapp`, `docs-site`, Account/Settings avatar, `🔍` Search) is click-blocked.
        // - Beat 4 (complete): keep top 46 pt header AND bottom 56 pt footer (Account/Settings + `🔍` Search) blocked.
        let topStripRect: NSRect?
        let bottomStripRect: NSRect?
        switch beat {
        case .shortcuts:
            if state.nextRequiredShortcutID == "visitWebsite" {
                if OmnibarPlacement.current == .compact {
                    topStripRect = nil
                } else {
                    let tabStripH: CGFloat = 36
                    topStripRect = NSRect(x: appRect.minX + rightHalfX, y: appRect.maxY - tabStripH, width: rightHalfW, height: tabStripH)
                }
                bottomStripRect = nil
            } else if state.nextRequiredShortcutID == nil {
                let tabStripH: CGFloat = 40
                topStripRect = NSRect(x: appRect.minX + sidebarW, y: appRect.maxY - tabStripH, width: contentW, height: tabStripH)
                bottomStripRect = nil
            } else {
                topStripRect = nil
                bottomStripRect = nil
            }
        case .jumpBack:
            let strips = beat4SidebarBlockerRects(
                appRect: appRect,
                sidebarW: sidebarW,
                targetRowRect: state.isBeat4WorkspaceRevealed ? nil : targetRowRect,
                isolated: !state.isBeat4WorkspaceRevealed
            )
            topStripRect = strips.top
            bottomStripRect = strips.bottom
        case .chat:
            // Block top 42 pt tab strip & pane header tools over Agent Chat while leaving the transcript scrollable & inspectable.
            let tabStripH: CGFloat = 42
            topStripRect = NSRect(x: appRect.minX + sidebarW, y: appRect.maxY - tabStripH, width: contentW, height: tabStripH)
            bottomStripRect = nil
        case .browser:
            topStripRect = nil
            bottomStripRect = nil
        }

        applyBlockerWindow(sidebarHeaderBlockerWindow, frame: topStripRect, level: shieldLevel)
        applyBlockerWindow(sidebarBottomBlockerWindow, frame: bottomStripRect, level: shieldLevel)

        if beat != .jumpBack || !state.isBeat4WorkspaceRevealed { mask.dismissNewMessageSpotlight(animated: true) }
        if beat != .chat { mask.dismissNativeClickCursor() }
        mask.update(spotlightRect: spotlightRect, sidebarWidth: sidebarW, wholeWindowDimOpacity: wholeWindowDimOpacity, instant: !shieldWasVisible, showSidebarPointer: showSidebarPointer, sidebarNudged: sidebarNudged, targetRowRect: targetRowRect)
        if shouldFloatAboveDock { shield.orderFrontRegardless() }

        // Track `checkout-api`'s live sidebar row position during Beat 4 so if a notification
        // promotes `checkout-api` to Row 0 (or the sidebar scrolls/resizes), both the highlight
        // AND the above/below sidebar click-blockers glide with it in lockstep.
        if showSidebarPointer {
            if beat4RowTrackTask == nil {
                beat4RowTrackTask = Task { [weak self] in
                    while let self, !Task.isCancelled {
                        guard self.isPresented, self.state.stage == .tour, self.state.tourBeat == .jumpBack, !self.state.isBeat4WorkspaceRevealed else {
                            self.beat4RowTrackTask = nil
                            return
                        }
                        if let rect = self.host?.beat4TargetRowRectInWindow(),
                           let backdrop = self.backdropWindow {
                            self.spotlightMaskView?.updateTargetRowRect(rect, animated: true)
                            let screen = self.resolveLockedStageScreen()
                            let curScreenFrame = screen?.frame ?? backdrop.frame
                            let notchTop = SplashStageGeometry.notchTop(for: screen)
                            let (_, curAppRect, _) = self.tourBandFrames(screenFrame: curScreenFrame, notchTop: notchTop)
                            let curSidebarW = max(180, min(curAppRect.width * 0.32, self.host?.sidebarWidth() ?? 222))
                            let strips = self.beat4SidebarBlockerRects(
                                appRect: curAppRect,
                                sidebarW: curSidebarW,
                                targetRowRect: rect,
                                isolated: true
                            )
                            let lvl = self.shouldFloatAboveDock ? StageLayer.shield : .normal
                            self.applyBlockerWindow(self.sidebarHeaderBlockerWindow, frame: strips.top, level: lvl)
                            self.applyBlockerWindow(self.sidebarBottomBlockerWindow, frame: strips.bottom, level: lvl)
                        }
                        await OnboardingClock.pause(milliseconds: 90)
                    }
                }
            }
        } else {
            beat4RowTrackTask?.cancel()
            beat4RowTrackTask = nil
        }

        // Update tightly-sized interactive Beat 2 Omnibar Coachmark window (with generous transparent
        // shadow margins so the drop shadow blends seamlessly to 0% alpha with zero rectangular clipping).
        // Hide the coachmark as soon as the user has typed any text in the omnibar, and restore it if
        // they backspace back to an empty omnibar.
        isOmnibarTypedNonEmpty = showOmnibarCoachmark ? hasNonEmptyOmnibarText() : false
        if let cmWin = coachmarkWindow {
            coachmarkView?.setNudged(coachmarkNudged)
            if showOmnibarCoachmark {
                let winSize = NSSize(width: 448, height: 126)
                let topShadowPad: CGFloat = 12
                var anchorX = appRect.minX + coachmarkAnchorX
                var anchorBottomY = appRect.maxY - (OmnibarPlacement.current == .compact ? 46 : 84)
                if let appWindow = featuredAppWindow,
                   let field = findOmnibarField(in: appWindow.contentView, minMidX: rightHalfX) {
                    let fieldInWin = field.convert(field.bounds, to: nil)
                    let fieldOnScreen = appWindow.convertToScreen(fieldInWin)
                    anchorX = fieldOnScreen.midX
                    anchorBottomY = fieldOnScreen.minY - 4
                }
                let x = max(appRect.minX + 8, min(appRect.maxX - winSize.width - 8, anchorX - winSize.width * 0.5))
                let y = max(appRect.minY + 12, anchorBottomY - winSize.height + topShadowPad)
                let targetFrame = NSRect(origin: NSPoint(x: x, y: y), size: winSize)
                lastCoachmarkFrame = targetFrame
                cmWin.setFrame(targetFrame, display: true)
                cmWin.level = shouldFloatAboveDock ? StageLayer.tourHUD : .normal
                if shouldFloatAboveDock && !isOmnibarTypedNonEmpty {
                    if !cmWin.isVisible {
                        cmWin.alphaValue = 0
                        cmWin.orderFrontRegardless()
                        NSAnimationContext.runAnimationGroup { ctx in // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                            ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.22 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                            cmWin.animator().alphaValue = 1 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                        }
                    } else {
                        cmWin.alphaValue = 1
                        cmWin.orderFrontRegardless()
                    }
                } else if cmWin.isVisible {
                    cmWin.orderOut(nil)
                }
            } else if cmWin.isVisible {
                cmWin.orderOut(nil)
            }
        }
    }

    private func applyBlockerWindow(_ window: ImmersiveStageWindow?, frame: NSRect?, level: NSWindow.Level) {
        guard let window else { return }
        if let rect = frame, rect.width > 1, rect.height > 1 {
            window.setFrame(rect, display: false)
            window.level = level
            window.alphaValue = 1
            if shouldFloatAboveDock { window.orderFrontRegardless() }
        } else {
            window.orderOut(nil)
        }
    }

    private func beat4SidebarBlockerRects(
        appRect: NSRect,
        sidebarW: CGFloat,
        targetRowRect: NSRect?,
        isolated: Bool
    ) -> (top: NSRect?, bottom: NSRect?) {
        if isolated, let row = targetRowRect, row.height > 8 {
            // Leave ONLY the exact `checkout-api` row (+2 pt generous vertical tolerance) clickable;
            // block everything above (traffic lights, toggle, `+`, `Chief`) and below (other workspaces, Account/Settings, `🔍` Search).
            let pad: CGFloat = 2
            let rowScreenMinY = appRect.minY + row.minY - pad
            let rowScreenMaxY = appRect.minY + row.maxY + pad
            let topH = max(0, appRect.maxY - rowScreenMaxY)
            let bottomH = max(0, rowScreenMinY - appRect.minY)
            let topRect = topH > 1 ? NSRect(x: appRect.minX, y: rowScreenMaxY, width: sidebarW, height: topH) : nil
            let bottomRect = bottomH > 1 ? NSRect(x: appRect.minX, y: appRect.minY, width: sidebarW, height: bottomH) : nil
            return (topRect, bottomRect)
        }
        // Fallback / post-completion: block top 46 pt header (traffic lights, `+`, toggle) AND bottom 56 pt footer (Account/Settings + `🔍` Search).
        let topH: CGFloat = 46
        let bottomH: CGFloat = 56
        return (
            NSRect(x: appRect.minX, y: appRect.maxY - topH, width: sidebarW, height: topH),
            NSRect(x: appRect.minX, y: appRect.minY, width: sidebarW, height: bottomH)
        )
    }

    private func runCalculatorDemo() async -> Bool {
        guard isPresented, state.stage == .tour, state.tourBeat == .browser,
              let backdrop = backdropWindow else { return false }
        let screen = resolveLockedStageScreen()
        let screenFrame = screen?.frame ?? backdrop.frame
        let notchTop = SplashStageGeometry.notchTop(for: screen)
        let (_, showcaseAppRect, _) = tourBandFrames(screenFrame: screenFrame, notchTop: notchTop)
        let level = shouldFloatAboveDock ? StageLayer.tourHUD : .normal
        return await calculatorDemo.presentAndRun(
            anchoredTo: showcaseAppRect,
            level: level,
            onClick: { [weak self] in
                guard let self, self.state.stage == .tour, self.state.tourBeat == .browser else { return }
                self.state.sound.play(.mouseClick)
            }
        )
    }

    private func handleBlockedClick() {
        guard isPresented, state.stage == .tour else { return }
        if state.isCurrentBeatGated {
            let now = CFAbsoluteTimeGetCurrent()
            let minGap: CFAbsoluteTime = state.tourBeat == .jumpBack ? 0.38 : 0.65
            guard now - lastBlockedNudgeTime >= minGap else { return }
            lastBlockedNudgeTime = now
            state.triggerGatedNudge()
        } else if state.isReadyToContinueTour {
            handleContinueAttentionClick()
        }
    }

    private func handleContinueAttentionClick() {
        guard isPresented, state.stage == .tour, state.isReadyToContinueTour else { return }
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastBlockedNudgeTime >= 0.45 else { return }
        lastBlockedNudgeTime = now
        state.triggerContinueNudge()
    }

    private static let lockedCollectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle,
    ]

    /// Returns the display onboarding started on as long as it remains connected, preventing
    /// onboarding from drifting onto a second monitor after external window/space gestures.
    func resolveLockedStageScreen() -> NSScreen? {
        if let locked = lockedStageScreen,
           NSScreen.screens.contains(where: { $0 === locked }) {
            lockedStageScreenFrame = locked.frame
            return locked
        }
        if let lockedFrame = lockedStageScreenFrame,
           let matched = NSScreen.screens.first(where: { $0.frame == lockedFrame }) {
            lockedStageScreen = matched
            return matched
        }
        let fallback = backdropWindow?.screen ?? featuredAppWindow?.screen ?? OnboardingScreen.preferred()
        lockedStageScreen = fallback
        lockedStageScreenFrame = fallback?.frame
        return fallback
    }

    private func setLockedAppWindowFrame(
        _ frame: NSRect,
        on appWindow: NSWindow,
        animatedDuration: TimeInterval = 0,
        timing: CAMediaTimingFunction? = nil
    ) {
        lockedAppWindowFrame = frame
        let alreadyAtFrame = abs(appWindow.frame.minX - frame.minX) < 0.5
            && abs(appWindow.frame.minY - frame.minY) < 0.5
            && abs(appWindow.frame.width - frame.width) < 0.5
            && abs(appWindow.frame.height - frame.height) < 0.5
        guard !alreadyAtFrame else { return }

        if animatedDuration <= 0 {
            isProgrammaticallyUpdatingAppWindowFrame = true
            appWindow.setFrame(frame, display: true)
            isProgrammaticallyUpdatingAppWindowFrame = false
            return
        }

        isProgrammaticallyUpdatingAppWindowFrame = true
        NSAnimationContext.runAnimationGroup({ ctx in // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            ctx.duration = animatedDuration
            if let timing {
                ctx.timingFunction = timing
            }
            appWindow.animator().setFrame(frame, display: true) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        }, completionHandler: { [weak self] in
            MainDelivery().run { [weak self] in
                guard let self else { return }
                if self.lockedAppWindowFrame == frame {
                    self.isProgrammaticallyUpdatingAppWindowFrame = false
                }
            }
        })
    }

    /// Snaps `featuredAppWindow` back to its locked frame, screen, and Space whenever an external
    /// window manager (Rectangle/Magnet/Raycast), macOS tiling shortcut, Window menu action, or
    /// Mission Control / Space transition tries to move, resize, minimize, or fullscreen it.
    private func enforceFeaturedAppWindowLock() {
        guard isPresented,
              !isProgrammaticallyUpdatingAppWindowFrame,
              !isAnimatingSplashExpansion,
              !isEnforcingWindowLock,
              let appWindow = featuredAppWindow else {
            return
        }
        isEnforcingWindowLock = true
        defer { isEnforcingWindowLock = false }

        if appWindow.isMiniaturized {
            appWindow.deminiaturize(nil)
        }
        if appWindow.styleMask.contains(.fullScreen) {
            appWindow.toggleFullScreen(nil)
        }
        appWindow.isMovable = false
        appWindow.isMovableByWindowBackground = false
        if appWindow.collectionBehavior != Self.lockedCollectionBehavior {
            appWindow.collectionBehavior = Self.lockedCollectionBehavior
        }

        if let target = lockedAppWindowFrame {
            let drifted = abs(appWindow.frame.minX - target.minX) > 0.5
                || abs(appWindow.frame.minY - target.minY) > 0.5
                || abs(appWindow.frame.width - target.width) > 0.5
                || abs(appWindow.frame.height - target.height) > 0.5
            if drifted {
                setLockedAppWindowFrame(target, on: appWindow)
                if state.stage == .splash, let screen = resolveLockedStageScreen() {
                    let screenFrame = screen.frame
                    let notchTop = SplashStageGeometry.notchTop(for: screen)
                    let splashRect = splashAppFrame(screenFrame: screenFrame, notchTop: notchTop)
                    opticalScaler.applyTracked(window: appWindow, visualRect: splashRect, alpha: splashWindowRevealedAlpha)
                }
            }
        }

        if let backdrop = backdropWindow, let screen = resolveLockedStageScreen() {
            if backdrop.frame != screen.frame {
                backdrop.setFrame(screen.frame, display: false)
            }
            if handoff.isIdle {
                let showsApp = state.stage == .splash || state.stage == .tour || state.stage == .personalize
                if shouldFloatAboveDock {
                    backdrop.level = StageLayer.backdrop
                    backdrop.orderFrontRegardless()
                }
                if showsApp {
                    if state.stage == .tour || state.stage == .personalize {
                        appWindow.alphaValue = 1
                        opticalScaler.setTreeAlpha(1, window: appWindow)
                    }
                    appWindow.level = shouldFloatAboveDock ? StageLayer.app : .normal
                    appWindow.order(.above, relativeTo: backdrop.windowNumber)
                } else {
                    appWindow.order(.below, relativeTo: backdrop.windowNumber)
                }
                if shouldFloatAboveDock {
                    if let overlay = overlayWindow, overlay.isVisible {
                        overlay.level = StageLayer.overlay
                        overlay.orderFrontRegardless()
                    }
                    if state.stage == .tour {
                        tourTopWindow?.level = StageLayer.tourHUD
                        tourBottomWindow?.level = StageLayer.tourHUD
                        tourTopWindow?.orderFrontRegardless()
                        tourBottomWindow?.orderFrontRegardless()
                    }
                }
            }
        }
    }

    private func lockFeaturedAppWindow(_ appWindow: NSWindow) {
        if savedAppWindowFrame == nil { savedAppWindowFrame = appWindow.frame }
        if savedAppWindowLevel == nil { savedAppWindowLevel = appWindow.level }
        if savedAppWindowMovable == nil { savedAppWindowMovable = appWindow.isMovable }
        if savedAppWindowMovableByBg == nil { savedAppWindowMovableByBg = appWindow.isMovableByWindowBackground }
        if savedAppWindowResizable == nil { savedAppWindowResizable = appWindow.styleMask.contains(.resizable) }
        if savedAppWindowCollectionBehavior == nil { savedAppWindowCollectionBehavior = appWindow.collectionBehavior }

        appWindow.isMovable = false
        appWindow.isMovableByWindowBackground = false
        appWindow.collectionBehavior = Self.lockedCollectionBehavior
        appWindow.styleMask.insert(.miniaturizable)
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            appWindow.standardWindowButton(kind)?.isHidden = false
            appWindow.standardWindowButton(kind)?.isEnabled = true
        }
    }

    private func finalRestoredAppFrame(for appWindow: NSWindow, completed: Bool) -> NSRect {
        let screen = resolveLockedStageScreen() ?? appWindow.screen
        let screenFrame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var visible = screen?.visibleFrame ?? screenFrame
        // While `hideMenuBar` / `hideDock` is still unwinding, `screen.visibleFrame` may still report
        // the full screen; prefer the true desktop visibleFrame captured before onboarding hid them.
        if let savedVisible = savedDesktopVisibleFrame,
           screenFrame.intersects(savedVisible),
           visible.height >= screenFrame.height - 8,
           savedVisible.height < visible.height - 8 {
            visible = savedVisible
        }

        return Self.restoredAppFrame(saved: savedAppWindowFrame, visible: visible, completed: completed,
                                     keepsSaved: keepsAppWindowFrame)
    }

    /// The app window's frame when the walk ends. A finished walk opens a new person's window as a fresh launch
    /// does (`WindowPlacement.newWindowSize`, centered, inside the visible frame; Leo, 2026-12-07, of the
    /// walk's old full-desktop or tall window: "why is it a square anyways"). With `keepsSaved` (the person
    /// had their own window) and every exit cut short, it is the frame from before the walk, kept on the
    /// visible desktop.
    nonisolated static func restoredAppFrame(saved: NSRect?, visible: NSRect, completed: Bool, keepsSaved: Bool) -> NSRect {
        if completed, !keepsSaved || saved == nil {
            // A new person's first window: the same window a fresh launch without the walk opens.
            return WindowPlacement.frame(size: WindowPlacement.newWindowSize, parentFrame: nil, visible: visible)
        }

        if let saved {
            let width = min(saved.width, visible.width)
            let height = min(saved.height, visible.height)
            let x = max(visible.minX, min(visible.maxX - width, saved.minX))
            let y = max(visible.minY, min(visible.maxY - height, saved.minY))
            return NSRect(x: round(x), y: round(y), width: round(width), height: round(height))
        }
        return visible
    }

    private func restoreAppWindow(_ appWindow: NSWindow, completed: Bool, behind backdrop: NSWindow?) {
        lockedAppWindowFrame = nil
        lockedStageScreen = nil
        lockedStageScreenFrame = nil
        isProgrammaticallyUpdatingAppWindowFrame = false
        appWindow.ignoresMouseEvents = false
        opticalScaler.setTreeAlpha(1, window: appWindow)
        appWindow.isMovable = savedAppWindowMovable ?? true
        appWindow.isMovableByWindowBackground = savedAppWindowMovableByBg ?? false
        if savedAppWindowResizable ?? true {
            appWindow.styleMask.insert(.resizable)
        }
        appWindow.styleMask.insert(.miniaturizable)
        if let savedBehavior = savedAppWindowCollectionBehavior {
            appWindow.collectionBehavior = savedBehavior
        }
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            appWindow.standardWindowButton(kind)?.isHidden = false
            appWindow.standardWindowButton(kind)?.isEnabled = true
        }
        appWindow.level = savedAppWindowLevel ?? .normal

        let targetFrame = finalRestoredAppFrame(for: appWindow, completed: completed)
        resetSavedAppWindowState()
        appWindow.setFrame(targetFrame, display: true)
        appWindow.contentView?.layoutSubtreeIfNeeded()
        appWindow.alphaValue = 1
        if let backdrop {
            appWindow.order(.below, relativeTo: backdrop.windowNumber)
        } else {
            appWindow.orderFront(nil)
        }
    }

    private func resetSavedAppWindowState() {
        savedAppWindowFrame = nil; savedDesktopVisibleFrame = nil; savedAppWindowLevel = nil
        savedAppWindowMovable = nil; savedAppWindowMovableByBg = nil; savedAppWindowResizable = nil
        savedAppWindowCollectionBehavior = nil
    }

    // MARK: - App Activation & Display Resilience (Never Trap External Apps or System Settings)

    /// Called by `AppDelegate.applicationDidChangeScreenParameters` when displays reconfigure.
    public func handleScreenParametersChanged() {
        guard isPresented, handoff.stageScreenChanged() else { return }
        applyWindowLayout(stage: state.stage, beat: state.tourBeat)
    }

    /// Called by `WindowController` when the featured app window moves, resizes, changes screen,
    /// miniaturizes, enters fullscreen, or changes occlusion/Space state.
    public func handleWindowGeometryEvent(_ window: NSWindow) {
        guard isPresented, window === featuredAppWindow else { return }
        enforceFeaturedAppWindowLock()
    }

    /// Called by `WindowController.windowWillClose` if the featured cmux window somehow closes mid-onboarding.
    public func handleWindowWillClose(_ window: NSWindow) {
        guard isPresented, window === featuredAppWindow else { return }
        featuredAppWindow = nil
        recoverFeaturedAppWindowIfNeeded()
    }

    /// Called by `AppDelegate.applicationDidUnhide` after Cmd+H / Hide.
    public func handleAppDidUnhide() {
        guard isPresented else { return }
        ensureFeaturedWindowVisibleIfNeeded()
    }

    /// Called by `WindowController.windowDidResignKey` and `ImmersiveStageWindow.resignKey`.
    public func handleWindowDidResignKey(_ resigned: NSWindow) {
        guard isPresented else { return }
        if let panel = NSApp.keyWindow as? NSSavePanel {
            let aboveOverlay = NSWindow.Level(rawValue: StageLayer.overlay.rawValue + 1)
            if panel.level.rawValue < aboveOverlay.rawValue {
                panel.level = aboveOverlay
                panel.orderFrontRegardless()
            }
            return
        }
        guard isAppActive,
              NSApp.isActive,
              let appWindow = featuredAppWindow,
              resigned === appWindow,
              (state.stage == .splash || state.stage == .tour || state.stage == .personalize),
              NSApp.keyWindow !== appWindow else { return }
        FocusRoute(.system, "immersive onboarding keep featured window key").makeKey(appWindow)
    }

    private func findOmnibarField(in view: NSView?, minMidX: CGFloat = 0) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField,
           String(describing: type(of: field)).contains("AddressField"),
           !field.isHiddenOrHasHiddenAncestor {
            let midX = field.convert(field.bounds, to: nil).midX
            if midX >= minMidX {
                return field
            }
        }
        for subview in view.subviews {
            if let found = findOmnibarField(in: subview, minMidX: minMidX) {
                return found
            }
        }
        return nil
    }

    private func hasNonEmptyOmnibarText() -> Bool {
        guard let appWindow = featuredAppWindow else { return false }
        if let textView = appWindow.firstResponder as? NSTextView,
           let delegate = textView.delegate,
           String(describing: type(of: delegate)).contains("AddressField") {
            return !textView.string.isEmpty
        }
        if let field = findOmnibarField(in: appWindow.contentView) {
            let text = field.currentEditor()?.string ?? field.stringValue
            return !text.isEmpty
        }
        return false
    }

    private func syncOmnibarCoachmarkVisibility() {
        guard isPresented,
              state.stage == .tour,
              state.tourBeat == .shortcuts,
              state.nextRequiredShortcutID == "visitWebsite",
              let cmWin = coachmarkWindow else {
            return
        }
        let nonEmpty = hasNonEmptyOmnibarText()
        guard nonEmpty != isOmnibarTypedNonEmpty else { return }
        isOmnibarTypedNonEmpty = nonEmpty
        if nonEmpty {
            if cmWin.isVisible {
                cmWin.orderOut(nil)
            }
        } else if shouldFloatAboveDock {
            if lastCoachmarkFrame.width > 1 {
                cmWin.setFrame(lastCoachmarkFrame, display: true)
            }
            cmWin.level = StageLayer.tourHUD
            if !cmWin.isVisible {
                cmWin.alphaValue = 0
                cmWin.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { ctx in // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                    ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                    cmWin.animator().alphaValue = 1 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                }
            }
        }
    }

    /// Another app took the front: `ImmersiveStageHandoff` drops the stack to `.normal` on Permissions and
    /// Import (System Settings, panels, Keychain sheets open in front); other stages keep it above the Dock.
    public func handleAppDidResignActive() {
        guard isPresented else { return }
        isAppActive = false
        handoff.appResigned()
    }

    /// True while onboarding owns and locks `window` against close, minimize, zoom, or fullscreen.
    public func isLockingWindow(_ window: NSWindow) -> Bool {
        isPresented && window === featuredAppWindow
    }

    /// Dock click or app reopen while onboarding is presented: keep focus on the onboarding stage and
    /// its featured cmux window instead of opening or raising unrelated windows.
    public func handleAppReopen() {
        guard isPresented else { return }
        if !handoff.isIdle {
            handoff.handoffReturn()
        }
        isAppActive = true
        FocusRoute(.person, "immersive onboarding reopen").activateApp()
        ensureFeaturedWindowVisibleIfNeeded()
    }

    private func liveFeaturedAppWindow() -> NSWindow? {
        if let current = featuredAppWindow,
           (current === host?.realAppWindow() || current.isVisible) {
            return current
        }
        return host?.realAppWindow()
    }

    private func ensureFeaturedWindowVisibleIfNeeded() {
        guard isPresented, handoff.isIdle, !isAnimatingSplashExpansion else { return }
        let showsApp = state.stage == .splash || state.stage == .tour || state.stage == .personalize
        guard showsApp else { return }
        guard let appWindow = liveFeaturedAppWindow() else {
            recoverFeaturedAppWindowIfNeeded()
            return
        }
        if featuredAppWindow !== appWindow {
            featuredAppWindow = appWindow
            lockFeaturedAppWindow(appWindow)
        }
        if !appWindow.isVisible || appWindow.isMiniaturized || appWindow.alphaValue < 0.99 {
            applyWindowLayout(stage: state.stage, beat: state.tourBeat)
            return
        }
        enforceFeaturedAppWindowLock()
        if isAppActive, (state.stage == .tour || state.stage == .personalize || state.stage == .splash), !appWindow.isKeyWindow {
            FocusRoute(.system, "immersive onboarding restore featured window key").makeKey(appWindow)
        }
    }

    private func recoverFeaturedAppWindowIfNeeded() {
        guard isPresented, windowRecoveryTask == nil else { return }
        windowRecoveryTask = Task { [weak self] in
            defer { self?.windowRecoveryTask = nil }
            guard let self, self.isPresented else { return }
            let recovered = await self.host?.recoverFeaturedWindow()
            guard !Task.isCancelled, self.isPresented, let appWindow = recovered ?? self.host?.realAppWindow() else { return }
            self.featuredAppWindow = appWindow
            self.lockFeaturedAppWindow(appWindow)
            if self.state.stage == .personalize {
                await self.host?.preparePersonalizeStage()
            }
            guard !Task.isCancelled, self.isPresented else { return }
            self.applyWindowLayout(stage: self.state.stage, beat: self.state.tourBeat)
        }
    }

    /// Restore the exact `StageLayer` stack as soon as the user returns to cmux.
    public func handleAppDidBecomeActive() {
        guard isPresented else { return }
        isAppActive = true
        guard !isAnimatingSplashExpansion, handoff.isIdle else { return }
        if handoff.refocused() {
            ensureFeaturedWindowVisibleIfNeeded()
            return
        }
        applyWindowLayout(stage: state.stage, beat: state.tourBeat)
    }

    private func installRightClickMonitor() {
        removeRightClickMonitor()
        rightClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown, .scrollWheel]) { [weak self] event in
            guard let self, self.isPresented, self.handoff.isIdle else { return event }
            if self.spotlightMaskView?.isNewMessageSpotlightActive == true {
                self.spotlightMaskView?.dismissNewMessageSpotlight(animated: true)
            }
            if event.type == .scrollWheel { return event }
            if event.type == .rightMouseDown {
                if let appWindow = self.featuredAppWindow, event.window === appWindow { return nil }
                return event
            }
            if let appWindow = self.featuredAppWindow, event.window === appWindow {
                let loc = event.locationInWindow
                let bounds = NSRect(origin: .zero, size: appWindow.frame.size)
                // Swallow outer border clicks (6pt) so users cannot grab edges to resize `featuredAppWindow`.
                let edgeMargin: CGFloat = 6
                if loc.x <= edgeMargin
                    || loc.x >= bounds.width - edgeMargin
                    || loc.y <= edgeMargin
                    || loc.y >= bounds.height - edgeMargin {
                    return nil
                }
                // Swallow clicks on the three traffic lights (close / minimize / zoom) while keeping
                // them enabled so macOS renders their vivid red/yellow/green colors.
                for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                    if let btn = appWindow.standardWindowButton(kind) {
                        let btnRect = btn.convert(btn.bounds, to: nil)
                        if btnRect.insetBy(dx: -3, dy: -3).contains(loc) {
                            return nil
                        }
                    }
                }
            }
            // Swallow ALL clicks onto the featured app window during Splash expansion or Beat 1
            // watch-only playback so nothing can open menus, steal composer focus, or interrupt.
            if self.isAnimatingSplashExpansion || (self.state.stage == .tour && self.state.tourBeat == .chat) {
                if let appWindow = self.featuredAppWindow, event.window === appWindow {
                    return nil
                }
            }
            // Left-click anywhere outside the HUD controls when a Tour beat is ready to Continue:
            // give the Continue / Next button a minimal attention hop without blocking app interaction.
            if self.state.stage == .tour, self.state.isReadyToContinueTour {
                let win = event.window
                if win === self.backdropWindow
                    || win === self.clickBlockerWindow
                    || win === self.sidebarHeaderBlockerWindow
                    || win === self.sidebarBottomBlockerWindow
                    || win === self.featuredAppWindow {
                    self.handleContinueAttentionClick()
                }
            }
            return event
        }
    }

    private func removeRightClickMonitor() {
        if let rightClickMonitor {
            NSEvent.removeMonitor(rightClickMonitor)
            self.rightClickMonitor = nil
        }
    }

    private func updateSafeInsetsAndShowcaseRect(screenFrame: NSRect, notchTop: CGFloat) {
        // Onboarding sits above the Dock and Menu Bar, so bottom inset is minimal while top inset
        // respects hardware camera notches (`screen.safeAreaInsets.top`), independent of `.autoHideMenuBar`.
        let metrics = SplashStageGeometry.stageMetrics(screenFrame: screenFrame, notchTop: notchTop)
        state.safeTopInset = metrics.safeTop
        state.safeBottomInset = 18
        state.safeLeftInset = 0
        state.safeRightInset = 0

        let appRect = metrics.showcaseAppRect
        let cssX = appRect.minX - screenFrame.minX
        let cssY = screenFrame.maxY - appRect.maxY
        state.showcaseCSSRect = CGRect(x: cssX, y: cssY, width: appRect.width, height: appRect.height)
        state.splashWindowCSSRect = metrics.splashWindowCSSRect
        state.refreshSplashSidebarMetrics()
        state.splashTabBarHeight = Metrics.tabStripHeight
    }

    /// Exact screen-space frame for the REAL live cmux window featured on Splash.
    /// Uses the exact aspect ratio of `showcaseRect` so `SLSSetWindowTransform` applies a strictly
    /// isotropic (`sx == sy`) scale on every display size.
    private func splashAppFrame(screenFrame: NSRect, notchTop: CGFloat) -> NSRect {
        SplashStageGeometry.stageMetrics(screenFrame: screenFrame, notchTop: notchTop).splashWindowAppKitRect
    }

    private func tourBandFrames(screenFrame: NSRect, notchTop: CGFloat) -> (top: NSRect, app: NSRect, bottom: NSRect) {
        let m = SplashStageGeometry.stageMetrics(screenFrame: screenFrame, notchTop: notchTop)
        return (m.topBandRect, m.showcaseAppRect, m.bottomBandRect)
    }

    private func personalizeAppFrame(screenFrame: NSRect, notchTop: CGFloat) -> NSRect {
        let sideMargin = max(24, min(140, round(screenFrame.width * 0.06)))
        let topMargin = max(max(48, notchTop + 18), round(screenFrame.height * 0.065))
        let bottomMargin = max(72, round(screenFrame.height * 0.085))
        let availH = max(520, screenFrame.height - topMargin - bottomMargin)
        let availW = max(920, screenFrame.width - sideMargin * 2)
        let width = round(min(2480, min(availW, max(min(availW, 1320), availH * 1.92))))
        let height = round(min(availH, max(520, width / 1.48)))
        return NSRect(
            x: round(screenFrame.minX + (screenFrame.width - width) * 0.5),
            y: round(screenFrame.minY + bottomMargin + (availH - height) * 0.5),
            width: width,
            height: height
        )
    }

    private func installLivePage(surface: ImmersiveOnboardingPageProvider.Surface, in window: NSWindow) -> PageWebView? {
        let provider = ImmersiveOnboardingPageProvider(state: state, surface: surface)
        let options = PageEngineOptions(fullFrameRate: true, requiresWebKit: .transparentOverlay, acceptsFirstMouse: true)
        guard let page = PageWebView(
            descriptor: .onboarding,
            routes: [PageRoute(prefix: "cmux.onboarding.", provider: provider)],
            options: options
        ) else {
            window.contentView = NSView(frame: NSRect(origin: .zero, size: window.frame.size))
            return nil
        }
        page.followsUIScale = false
        page.languageOverride = onboardingLanguageOverride(for: state.appLanguageCode)
        page.frame = NSRect(origin: .zero, size: window.frame.size)
        page.autoresizingMask = [.width, .height]
        window.contentView = page
        return page
    }

    private func makeStageWindow(frame: NSRect, acceptsKey: Bool, ignoresMouse: Bool, level: NSWindow.Level) -> ImmersiveStageWindow {
        let window = ImmersiveStageWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            acceptsKey: acceptsKey
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = ignoresMouse
        window.acceptsMouseMovedEvents = !ignoresMouse
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = Self.lockedCollectionBehavior
        window.level = level
        window.appearance = NSAppearance(named: .darkAqua)
        window.onResignKey = { [weak self, weak window] in
            guard let window else { return }
            self?.handleWindowDidResignKey(window)
        }
        return window
    }

    // MARK: - Keyboard Shortcuts (Gated Checks + Real Shortcut Practice + Dev Iteration)

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self, self.isPresented, !self.isLanguageMenuOpen, self.handoff.stageTakesKeys(event) else { return event }
            switch event.type {
            case .flagsChanged:
                self.handleFlagsChanged(event)
                return event
            case .keyUp:
                self.handleKeyUp(event)
                return event
            case .keyDown:
                return self.handleKey(event) ? nil : event
            default:
                return event
            }
        }
    }

    private func isLiveModifierPreviewAllowed() -> Bool {
        guard state.stage == .tour else { return false }
        if state.tourBeat == .shortcuts {
            if let req = state.nextRequiredShortcutID, req != "visitWebsite" {
                return true
            }
            return false
        }
        return state.tourBeat == .jumpBack && !state.isBeat4WorkspaceRevealed
    }

    private func handleFlagsChanged(_ event: NSEvent) {
        let mods = event.modifierFlags.intersection([.control, .option, .shift, .command])
        guard isLiveModifierPreviewAllowed() else {
            spotlightMaskView?.clearKeystrokeModifierPreview()
            return
        }
        var parts: [String] = []
        if mods.contains(.control) { parts.append("⌃") }
        if mods.contains(.option)  { parts.append("⌥") }
        if mods.contains(.shift)   { parts.append("⇧") }
        if mods.contains(.command) { parts.append("⌘") }
        // Only preview modifier chords that involve ⌘ or ⌃ (matching real shortcut combos).
        let hasShortcutMod = mods.contains(.command) || mods.contains(.control)
        if hasShortcutMod, !parts.isEmpty {
            spotlightMaskView?.updateKeystrokeModifierPreview(parts.joined(separator: " "))
        } else {
            spotlightMaskView?.clearKeystrokeModifierPreview()
        }
    }

    private func handleKeyUp(_ event: NSEvent) {
        spotlightMaskView?.noteCommittedKeyReleased()
        if state.stage == .tour, state.tourBeat == .shortcuts, state.nextRequiredShortcutID == "visitWebsite" {
            syncOmnibarCoachmarkVisibility()
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        if spotlightMaskView?.isNewMessageSpotlightActive == true { spotlightMaskView?.dismissNewMessageSpotlight(animated: true) }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased()

        // Always allow ⌘Q (never trap the user from quitting the app) and ⌘H (hide).
        if mods == [.command], key == "q" || key == "h" {
            return false
        }

        // Cmd+M: toggle onboarding music mute
        if mods == [.command], key == "m" {
            state.toggleMute()
            return true
        }

        if state.stage == .tour {
            // Beat 1 (auto-transitions on chime) and Beat 3 while Browser Use + Computer Use are still
            // running have no Continue button yet: stay locked and swallow Enter quietly until completion.
            if (state.tourBeat == .chat || ((state.tourBeat == .browser || state.isBeat4WorkspaceRevealed) && !state.tourBeatInteractiveComplete)),
               mods.isEmpty, event.keyCode == 36 || event.keyCode == 76 {
                return true
            }
            // Capture Return / Enter whenever Continue is available (Beat 2 post-completion, Beat 3, Beat 4).
            // Only let Return pass through during Beat 2 Step 3 (`visitWebsite`) so URL submission works.
            if mods.isEmpty, event.keyCode == 36 || event.keyCode == 76 {
                if state.tourBeat == .shortcuts {
                    if state.nextRequiredShortcutID == "visitWebsite" {
                        return false
                    }
                    if !event.isARepeat {
                        state.advance(respectGate: true)
                    }
                    return true
                }
                if !event.isARepeat {
                    state.advance(respectGate: true)
                }
                return true
            }

            if state.tourBeat == .shortcuts {
                // Ignore key-repeat on command/control combos so holding a key can never double-fire.
                if event.isARepeat, (mods.contains(.command) || mods.contains(.control)) {
                    return true
                }

                // Route the 4 Beat 2 practice shortcuts strictly through `triggerTourShortcut`, which
                // enforces single-step ordering and rejects both out-of-order and repeated shortcuts
                // (e.g., pressing ⇧⌘D again on Step 5 never creates a second split!).
                if mods == [.command], (key == "d" || event.keyCode == 2) {
                    state.triggerTourShortcut("splitRight")
                    return true
                }
                if mods == [.command], (key == "l" || event.keyCode == 37) {
                    if state.nextRequiredShortcutID == "visitWebsite" {
                        state.host?.performTourShortcut("focusLocation")
                        Task { [weak self] in
                            self?.syncOmnibarCoachmarkVisibility()
                        }
                        return true
                    }
                    state.triggerTourShortcut("focusLocation")
                    return true
                }
                if mods == [.command, .shift], (key == "d" || event.keyCode == 2) {
                    state.triggerTourShortcut("splitDown")
                    return true
                }
                if mods == [.control], (key == "`" || event.keyCode == 50) {
                    state.triggerTourShortcut("newSurface")
                    return true
                }

                // Only Step 3 (`visitWebsite`) allows typing in the browser omnibar while blocking
                // destructive/escaping Cmd and Ctrl shortcuts. Once all steps finish (`nextRequiredShortcutID == nil`),
                // lock all typing so only Enter / Continue advances to Beat 3.
                let allowTextInput = (state.nextRequiredShortcutID == "visitWebsite")
                if allowTextInput {
                    if mods.contains(.command) {
                        let allowedEditing = (mods == [.command] && ["a", "c", "v", "x", "z", "l"].contains(key ?? ""))
                            || (mods == [.command, .shift] && key == "z")
                            || (mods == [.command] && (event.keyCode == 51 || event.keyCode == 123 || event.keyCode == 124))
                        if allowedEditing {
                            Task { [weak self] in
                                self?.syncOmnibarCoachmarkVisibility()
                            }
                            return false
                        }
                        if state.isCurrentBeatGated {
                            handleBlockedClick()
                        }
                        return true
                    }
                    // Block Control shortcuts (⌃Tab, ⌃D EOF, ⌃W, etc.) that could switch tabs or close shells.
                    if mods.contains(.control) {
                        if state.isCurrentBeatGated {
                            handleBlockedClick()
                        }
                        return true
                    }
                    Task { [weak self] in
                        self?.syncOmnibarCoachmarkVisibility()
                    }
                    return false
                }

                // Steps 1, 2, 4, 5 are pure shortcut steps: swallow ALL other keystrokes so stray
                // typing, ⌃Tab, ⌃D, or Return can never leak into panes or corrupt the layout.
                handleBlockedClick()
                return true
            }

            if state.tourBeat == .jumpBack && !state.isBeat4WorkspaceRevealed {
                // Allow ⇧⌘U ("Jump to Latest Unread") to jump straight to `checkout-api`'s notification.
                if !event.isARepeat, mods == [.command, .shift], (key == "u" || event.keyCode == 32) {
                    spotlightMaskView?.flashKeystrokeHUD(keys: "⇧ ⌘ U", label: "Jump to Unread")
                    host?.performTourShortcut("jumpToUnread")
                    return true
                }
            }

            // On watch-only beats (Beat 1 & 3) and Beat 4 (sidebar click / ⇧⌘U), swallow ALL stray typing and
            // destructive shortcuts so the user cannot accidentally close panes, open palettes, or corrupt state.
            if mods.contains(.command) || mods.contains(.control) || mods.isEmpty {
                return true
            }
            return true
        }

        // Non-tour stages: block destructive background cmux shortcuts (⌘W, ⌘N, ⌘T, ⌘K, ⌘,, ⌘B, ⌘1-9, ⌃`, ⌃Tab)
        // while keeping standard text editing (⌘A/C/V/X/Z) available for webview inputs.
        if mods.contains(.command) {
            let allowedEditing = (mods == [.command] && ["a", "c", "v", "x", "z"].contains(key ?? ""))
                || (mods == [.command, .shift] && key == "z")
            return !allowedEditing
        }
        if mods.contains(.control) {
            return true
        }

        // While the Agents stage has an inline sign-in card open (e.g. Claude OAuth code paste field),
        // pass unmodified typing, arrows, and Return straight to the WKWebView input instead of firing
        // stage hotkeys (`m`, `r`, digits, arrows, Return).
        if state.stage == .agents && state.isAgentsInlineSignInActive {
            return false
        }

        if mods.isEmpty {
            switch event.keyCode {
            case 36, 76:
                guard !event.isARepeat else { return true }
                if state.stage == .welcomeCard, let page = overlayPage {
                    page.evaluate("window.__cmuxFinaleLaunch ? window.__cmuxFinaleLaunch() : null;")
                    return true
                }
                state.advance(respectGate: true)
                return true
            case 53 where state.stage == .personalize:
                guard !event.isARepeat else { return true }
                overlayPage?.evaluate("window.__cmuxPersonalizeToggle ? window.__cmuxPersonalizeToggle() : null;")
                return true
            case 124:
                state.advance(respectGate: true)
                return true
            case 123:
                state.goBack()
                return true
            default:
                break
            }
            if let ch = key {
                switch ch {
                case "m":
                    state.toggleMute()
                    return true
                default:
                    break
                }
            }
        }
        if state.stage == .splash {
            return true
        }
        return false
    }

    private func showLanguageMenu(surface: String, cssRect: CGRect) {
        guard isPresented, !isLanguageMenuOpen else { return }
        let page = (surface == "tourBottom" ? tourBottomPage : overlayPage) ?? overlayPage ?? tourBottomPage
        guard let page, page.window != nil else { return }

        let choices = state.appLanguageChoices
        let activeCode = state.appLanguageCode
        let handler = LanguageMenuHandler { [weak self] code in
            self?.state.setAppLanguage(code)
        }

        let menu = NSMenu(title: "Language")
        menu.autoenablesItems = false
        for (idx, choice) in choices.enumerated() {
            let item = NSMenuItem(title: choice.name, action: #selector(LanguageMenuHandler.pick(_:)), keyEquivalent: "")
            item.target = handler
            item.representedObject = choice.id
            item.state = (choice.id == activeCode) ? .on : .off
            menu.addItem(item)
            if idx == 0, choice.id == "system", choices.count > 1 {
                menu.addItem(.separator())
            }
        }
        menu.update()

        let menuSize = menu.size
        let menuWidth = max(172, menuSize.width)
        let viewHeight = page.bounds.height
        let desiredX = max(8, min(page.bounds.width - menuWidth - 8, cssRect.minX))
        let anchorY: CGFloat = page.isFlipped
            ? (cssRect.minY - 6 - menuSize.height)
            : (viewHeight - cssRect.minY + 6 + menuSize.height)
        let anchor = NSPoint(x: desiredX, y: anchorY)

        isLanguageMenuOpen = true
        defer { isLanguageMenuOpen = false }
        withExtendedLifetime(handler) {
            _ = menu.popUp(positioning: nil, at: anchor, in: page)
        }
    }

    private func onboardingLanguageOverride(for code: String) -> PageLanguageOverride {
        code == "system" ? .system : .code(code)
    }

    /// Applies the onboarding language switcher strictly to the onboarding overlay and HUD pages,
    /// leaving the live cmux app window and `app.language` setting completely untouched.
    private func applyOnboardingLanguageToStagePages(_ code: String) {
        let override = onboardingLanguageOverride(for: code)
        overlayPage?.languageOverride = override
        tourTopPage?.languageOverride = override
        tourBottomPage?.languageOverride = override
    }
}

@MainActor
private final class LanguageMenuHandler: NSObject {
    private let onSelect: @MainActor (String) -> Void

    init(onSelect: @escaping @MainActor (String) -> Void) {
        self.onSelect = onSelect
    }

    @objc func pick(_ sender: NSMenuItem) {
        if let code = sender.representedObject as? String {
            onSelect(code)
        }
    }
}

final class ImmersiveStageWindow: NSWindow {
    var acceptsKey: Bool
    var onResignKey: (@MainActor () -> Void)?
    /// Set by the hand-off while it runs: a stage window taking key is the person back on onboarding.
    var onBecomeKey: (@MainActor () -> Void)?

    init(contentRect: NSRect, styleMask: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool, acceptsKey: Bool) {
        self.acceptsKey = acceptsKey
        super.init(contentRect: contentRect, styleMask: styleMask, backing: backing, defer: flag)
    }

    override var canBecomeKey: Bool { acceptsKey }
    override var canBecomeMain: Bool { false }
    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }
    override func becomeKey() {
        super.becomeKey()
        onBecomeKey?()
    }
}

/// Plain transparent click-swallowing view placed inside `clickBlockerWindow` strictly over dimmed regions.
@MainActor
private final class ClickBlockerView: NSView {
    var onBlockedClick: (@MainActor () -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { self }
    override func mouseDown(with event: NSEvent) {
        onBlockedClick?()
    }
    override func mouseDragged(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func rightMouseDragged(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
}

/// Visual-only (`ignoresMouseEvents = true` window) GPU-composited spotlight mask over the real cmux window.
///
/// Dims irrelevant panes/sidebar with a smooth even-odd rounded cutout + luminous hairline rim, and
/// displays the gently bouncing `← Click webapp` indicator & pulsing row glow on Beat 4 without ever
/// interfering with real mouse clicks in the sidebar or active panes.
@MainActor
private final class OnboardingSpotlightMaskView: NSView {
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
    func presentAndWaitNewMessageSpotlight(_ circle: NewMessageSpotlightCircle) async { await newMessageSpotlight.presentAndWait(circle: circle, in: bounds) }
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
private final class KeystrokeHUDNSView: NSView {
    private let pill = NSView()
    private let keysLabel = NSTextField(labelWithString: "")
    private let divider = NSView()
    private let descLabel = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        pill.wantsLayer = true
        pill.layer?.cornerRadius = 15
        pill.layer?.cornerCurve = .continuous
        pill.layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.88).cgColor // colour-allow: approved immersive onboarding studio palette
        pill.layer?.borderWidth = 0.85
        pill.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        pill.layer?.shadowColor = NSColor.black.cgColor
        pill.layer?.shadowOpacity = 0.55
        pill.layer?.shadowRadius = 20
        pill.layer?.shadowOffset = CGSize(width: 0, height: -8)
        pill.layer?.opacity = 0
        addSubview(pill)

        let baseFont = NSFont.systemFont(ofSize: TypeScale.Base.heading, weight: .semibold)
        let roundedDesc = baseFont.fontDescriptor.withDesign(.rounded) ?? baseFont.fontDescriptor
        keysLabel.font = NSFont(descriptor: roundedDesc, size: TypeScale.Base.heading) ?? baseFont
        keysLabel.textColor = .white
        pill.addSubview(keysLabel)

        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.20).cgColor
        pill.addSubview(divider)

        descLabel.font = .systemFont(ofSize: TypeScale.Base.field, weight: .regular)
        descLabel.textColor = NSColor.white.withAlphaComponent(0.72)
        pill.addSubview(descLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        layoutPill()
    }

    func setContent(keys: String, label: String) {
        let attr = NSAttributedString(
            string: keys,
            attributes: [.font: keysLabel.font as Any, .foregroundColor: NSColor.white, .kern: 1.2]
        )
        keysLabel.attributedStringValue = attr
        descLabel.stringValue = label
        let hasLabel = !label.isEmpty
        divider.isHidden = !hasLabel
        descLabel.isHidden = !hasLabel
        layoutPill()
    }

    private func layoutPill() {
        keysLabel.sizeToFit()
        descLabel.sizeToFit()
        let hasLabel = !descLabel.isHidden
        let padX: CGFloat = 20
        let padY: CGFloat = 12
        let spacing: CGFloat = 13
        let contentW = keysLabel.frame.width + (hasLabel ? spacing + 1 + spacing + descLabel.frame.width : 0)
        let contentH = max(keysLabel.frame.height, hasLabel ? descLabel.frame.height : 0)
        let pillW = contentW + padX * 2
        let pillH = contentH + padY * 2
        pill.frame = NSRect(x: (bounds.width - pillW) * 0.5, y: (bounds.height - pillH) * 0.5, width: pillW, height: pillH)

        var x = padX
        keysLabel.frame = NSRect(x: x, y: (pillH - keysLabel.frame.height) * 0.5, width: keysLabel.frame.width, height: keysLabel.frame.height)
        x += keysLabel.frame.width
        if hasLabel {
            x += spacing
            divider.frame = NSRect(x: x, y: (pillH - 18) * 0.5, width: 1, height: 18)
            x += 1 + spacing
            descLabel.frame = NSRect(x: x, y: (pillH - descLabel.frame.height) * 0.5, width: descLabel.frame.width, height: descLabel.frame.height)
        }
    }

    func setState(visible: Bool, popped: Bool, duration: CFTimeInterval) {
        guard let layer = pill.layer else { return }
        let scale: CGFloat = visible ? (popped ? 1.055 : 1.0) : 0.93
        let yOff: CGFloat = visible ? 0 : -7
        let targetOp: Float = visible ? 1 : 0
        let cx = pill.bounds.midX
        let cy = pill.bounds.midY
        var t = CATransform3DTranslate(CATransform3DIdentity, cx, cy + yOff, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.borderColor = NSColor.white.withAlphaComponent(popped ? 0.36 : 0.18).cgColor
        if duration > 0.001 {
            let opA = CABasicAnimation(keyPath: "opacity") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            opA.fromValue = layer.presentation()?.opacity ?? layer.opacity
            opA.toValue = targetOp
            opA.duration = duration
            opA.timingFunction = CAMediaTimingFunction(name: .easeOut) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            layer.add(opA, forKey: "hud.opacity")

            let trA = CABasicAnimation(keyPath: "transform") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            trA.fromValue = layer.presentation()?.transform ?? layer.transform
            trA.toValue = t
            trA.duration = duration
            trA.timingFunction = CAMediaTimingFunction(name: .easeOut) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            layer.add(trA, forKey: "hud.transform")
        }
        layer.opacity = targetOp
        layer.transform = t
        CATransaction.commit()
    }
}

/// Pure AppKit Beat 4 sidebar row highlight + bouncing monochrome pointer pill.
@MainActor
private final class SidebarClickPointerNSView: NSView {
    private let ringView = NSView()
    private let pillView = NSView()
    private let arrowView = NSImageView()
    private let textLabel = NSTextField(labelWithString: "")
    private let keycapView = NSView()
    private let keycapLabel = NSTextField(labelWithString: "⇧ ⌘ U")

    private var sidebarWidth: CGFloat = 222
    private var rowHeight: CGFloat = 32
    private var isActive = false
    private var isNudged = false
    private var shakeHighlight = false
    private var shakeTask: Task<Void, Never>?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        ringView.wantsLayer = true
        ringView.layer?.cornerRadius = 8
        ringView.layer?.cornerCurve = .continuous
        addSubview(ringView)

        pillView.wantsLayer = true
        pillView.layer?.backgroundColor = NSColor(white: 0.11, alpha: 0.95).cgColor // colour-allow: approved immersive onboarding studio palette
        pillView.layer?.shadowColor = NSColor.black.cgColor
        pillView.layer?.shadowOpacity = 0.55
        pillView.layer?.shadowRadius = 14
        pillView.layer?.shadowOffset = CGSize(width: 0, height: -5)
        addSubview(pillView)

        if let img = NSImage(systemSymbolName: "arrow.left", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: TypeScale.Base.caption, weight: .semibold)) {
            arrowView.image = img
            arrowView.contentTintColor = NSColor.white.withAlphaComponent(0.86)
        }
        pillView.addSubview(arrowView)

        let bodyFont = NSFont.systemFont(ofSize: TypeScale.Base.detail, weight: .regular)
        let boldFont = NSFont.systemFont(ofSize: TypeScale.Base.detail, weight: .semibold)
        let attr = NSMutableAttributedString(string: "Click ", attributes: [.font: bodyFont, .foregroundColor: NSColor.white.withAlphaComponent(0.84)])
        attr.append(NSAttributedString(string: "checkout-api", attributes: [.font: boldFont, .foregroundColor: NSColor.white.withAlphaComponent(0.98)]))
        attr.append(NSAttributedString(string: " to open its notification", attributes: [.font: bodyFont, .foregroundColor: NSColor.white.withAlphaComponent(0.84)]))
        textLabel.attributedStringValue = attr
        textLabel.sizeToFit()
        pillView.addSubview(textLabel)

        keycapView.wantsLayer = true
        keycapView.layer?.cornerRadius = 6
        keycapView.layer?.cornerCurve = .continuous
        keycapView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.11).cgColor
        keycapView.layer?.borderWidth = 0.75
        keycapView.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        let capBase = NSFont.systemFont(ofSize: TypeScale.Base.caption, weight: .semibold)
        let capDesc = capBase.fontDescriptor.withDesign(.rounded) ?? capBase.fontDescriptor
        keycapLabel.font = NSFont(descriptor: capDesc, size: TypeScale.Base.caption) ?? capBase
        keycapLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        keycapLabel.sizeToFit()
        keycapView.addSubview(keycapLabel)
        pillView.addSubview(keycapView)

        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let ringW = max(80, sidebarWidth - 16)
        ringView.frame = NSRect(x: 8, y: (bounds.height - rowHeight) * 0.5, width: ringW, height: rowHeight)

        let capW = keycapLabel.frame.width + 14
        let capH = keycapLabel.frame.height + 6
        let arrowSide: CGFloat = 14
        let padX: CGFloat = 13
        let padY: CGFloat = 7
        let gap: CGFloat = 8
        let pillW = padX + arrowSide + gap + textLabel.frame.width + gap + capW + padX
        let pillH = max(textLabel.frame.height, capH) + padY * 2
        let pillX = 8 + ringW + 12
        pillView.frame = NSRect(x: pillX, y: (bounds.height - pillH) * 0.5, width: pillW, height: pillH)
        pillView.layer?.cornerRadius = pillH * 0.5

        var x = padX
        arrowView.frame = NSRect(x: x, y: (pillH - arrowSide) * 0.5, width: arrowSide, height: arrowSide)
        x += arrowSide + gap
        textLabel.frame = NSRect(x: x, y: (pillH - textLabel.frame.height) * 0.5, width: textLabel.frame.width, height: textLabel.frame.height)
        x += textLabel.frame.width + gap
        keycapView.frame = NSRect(x: x, y: (pillH - capH) * 0.5, width: capW, height: capH)
        keycapLabel.frame = NSRect(x: 7, y: 3, width: keycapLabel.frame.width, height: keycapLabel.frame.height)
    }

    func setMetrics(sidebarWidth: CGFloat, rowHeight: CGFloat) {
        self.sidebarWidth = sidebarWidth
        self.rowHeight = rowHeight
        needsLayout = true
    }

    func setStyle(isActive: Bool, isNudged: Bool) {
        let activeChanged = (self.isActive != isActive)
        self.isActive = isActive
        self.isNudged = isNudged
        applyAppearance()
        if activeChanged {
            updateBounceAnimation()
        }
    }

    func triggerShake() {
        shakeTask?.cancel()
        shakeTask = Task { [weak self] in
            guard let self else { return }
            self.shakeHighlight = true
            self.applyAppearance()
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer = self.ringView.layer {
                let anim = CAKeyframeAnimation(keyPath: "transform") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                let offsets: [CGFloat] = [0, -6, 6, -4.5, 4.5, -2.5, 2, 0]
                anim.values = offsets.map { NSValue(caTransform3D: CATransform3DMakeTranslation($0, 0, 0)) }
                anim.duration = 0.34 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                layer.add(anim, forKey: "sidebarRing.shake")
                await OnboardingClock.pause(milliseconds: 460)
            } else {
                await OnboardingClock.pause(milliseconds: 360)
            }
            guard !Task.isCancelled else { return }
            self.shakeHighlight = false
            self.applyAppearance()
        }
    }

    private func applyAppearance() {
        let emphasized = isNudged || shakeHighlight
        ringView.layer?.borderColor = NSColor.white.withAlphaComponent(shakeHighlight ? 0.85 : (emphasized ? 0.68 : 0.28)).cgColor
        ringView.layer?.borderWidth = shakeHighlight ? 1.6 : (emphasized ? 1.5 : 1.0)
        ringView.layer?.backgroundColor = NSColor.white.withAlphaComponent(shakeHighlight ? 0.12 : (emphasized ? 0.09 : 0.04)).cgColor
        pillView.layer?.borderColor = NSColor.white.withAlphaComponent(emphasized ? 0.65 : 0.24).cgColor
        pillView.layer?.borderWidth = emphasized ? 1.25 : 0.8
    }

    private func updateBounceAnimation() {
        pillView.layer?.removeAnimation(forKey: "sidebarPill.bounce")
        guard isActive, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer = pillView.layer else { return }
        let anim = CABasicAnimation(keyPath: "transform") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        anim.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        anim.toValue = NSValue(caTransform3D: CATransform3DMakeTranslation(7, 0, 0))
        anim.duration = 0.78 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        anim.autoreverses = true
        anim.repeatCount = .infinity
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        layer.add(anim, forKey: "sidebarPill.bounce")
    }
}

/// Pure AppKit Beat 2 omnibar popover coachmark with integrated top-center caret and quick-fill button.
@MainActor
private final class OmnibarCoachmarkCardNSView: NSView {
    override var isFlipped: Bool { true }

    private let bubbleLayer = CAShapeLayer()
    private let titleLabel = NSTextField(labelWithString: "Type any URL & press ↵")
    private let subtitleLabel = NSTextField(labelWithString: "Try cmux.com or any site you like.")
    private let actionButton = NSButton(title: "cmux.com →", target: nil, action: nil)
    private let onQuickFill: @MainActor () -> Void

    init(frame: NSRect, onQuickFill: @escaping @MainActor () -> Void) {
        self.onQuickFill = onQuickFill
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        bubbleLayer.fillColor = NSColor(white: 0.115, alpha: 0.97).cgColor // colour-allow: approved immersive onboarding studio palette
        bubbleLayer.strokeColor = NSColor.white.withAlphaComponent(0.16).cgColor
        bubbleLayer.lineWidth = 0.9
        bubbleLayer.shadowColor = NSColor.black.cgColor
        bubbleLayer.shadowOpacity = 0.46
        bubbleLayer.shadowRadius = 14
        bubbleLayer.shadowOffset = CGSize(width: 0, height: 7)
        layer?.addSublayer(bubbleLayer)

        titleLabel.font = .systemFont(ofSize: TypeScale.Base.body, weight: .semibold)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.96)
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)

        subtitleLabel.font = .systemFont(ofSize: TypeScale.Base.caption, weight: .regular)
        subtitleLabel.textColor = NSColor.white.withAlphaComponent(0.60)
        subtitleLabel.lineBreakMode = .byTruncatingTail
        addSubview(subtitleLabel)

        actionButton.isBordered = false
        actionButton.wantsLayer = true
        actionButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.94).cgColor
        actionButton.attributedTitle = NSAttributedString(
            string: "cmux.com →",
            attributes: [
                .font: NSFont.systemFont(ofSize: TypeScale.Base.caption, weight: .semibold),
                .foregroundColor: NSColor(white: 0.08, alpha: 1), // colour-allow: approved immersive onboarding studio palette
            ]
        )
        actionButton.target = self
        actionButton.action = #selector(handleQuickFill)
        addSubview(actionButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func handleQuickFill() {
        onQuickFill()
    }

    func setNudged(_ nudged: Bool) {
        bubbleLayer.strokeColor = NSColor.white.withAlphaComponent(nudged ? 0.52 : 0.16).cgColor
        bubbleLayer.lineWidth = nudged ? 1.25 : 0.9
    }

    override func layout() {
        super.layout()
        let cardW: CGFloat = 392
        let cardH: CGFloat = 68
        let cardX = (bounds.width - cardW) * 0.5
        let cardY: CGFloat = 12
        let cardRect = CGRect(x: cardX, y: cardY, width: cardW, height: cardH)
        bubbleLayer.frame = bounds
        bubbleLayer.path = Self.bubblePath(in: cardRect, cornerRadius: 13, caretWidth: 14, caretHeight: 7)

        titleLabel.sizeToFit()
        subtitleLabel.sizeToFit()
        let textX = cardX + 16
        titleLabel.frame = NSRect(x: textX, y: cardY + 19, width: 240, height: titleLabel.frame.height)
        subtitleLabel.frame = NSRect(x: textX, y: cardY + 19 + titleLabel.frame.height + 3, width: 240, height: subtitleLabel.frame.height)

        let btnW: CGFloat = 96
        let btnH: CGFloat = 28
        actionButton.frame = NSRect(x: cardRect.maxX - 16 - btnW, y: cardY + 7 + (cardH - 7 - btnH) * 0.5, width: btnW, height: btnH)
        actionButton.layer?.cornerRadius = btnH * 0.5 // radius-allow: full-pill onboarding coachmark CTA
    }

    private static func bubblePath(in rect: CGRect, cornerRadius: CGFloat, caretWidth: CGFloat, caretHeight: CGFloat) -> CGPath {
        let r = min(cornerRadius, min(rect.width, rect.height - caretHeight) * 0.5)
        let top = rect.minY + caretHeight
        let midX = rect.midX
        let halfCaret = caretWidth * 0.5
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX + r, y: top))
        path.addLine(to: CGPoint(x: midX - halfCaret, y: top))
        path.addLine(to: CGPoint(x: midX, y: rect.minY))
        path.addLine(to: CGPoint(x: midX + halfCaret, y: top))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: top))
        path.addArc(center: CGPoint(x: rect.maxX - r, y: top + r), radius: r, startAngle: -.pi * 0.5, endAngle: 0, clockwise: false)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addArc(center: CGPoint(x: rect.maxX - r, y: rect.maxY - r), radius: r, startAngle: 0, endAngle: .pi * 0.5, clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addArc(center: CGPoint(x: rect.minX + r, y: rect.maxY - r), radius: r, startAngle: .pi * 0.5, endAngle: .pi, clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX, y: top + r))
        path.addArc(center: CGPoint(x: rect.minX + r, y: top + r), radius: r, startAngle: .pi, endAngle: .pi * 1.5, clockwise: false)
        path.closeSubpath()
        return path
    }
}
