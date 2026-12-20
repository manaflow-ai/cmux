import AppKit
import CmuxNextCompat
import CmuxNextDesign

/// Immersive onboarding's side of every hand-off (`OnboardingHandoffRouter`): the borderless stack
/// floats above every app, the Dock and the menu bar (`StageLayer`), so whatever onboarding hands the
/// person to (System Settings and macOS's permission alerts, a browser's sign-in page, the cmux
/// window's terminal tab for an agent's login, an open panel) would open behind it.
///
/// - Begin: every stage window drops to `.normal` in place (never ordered in front of anything) and the
///   Dock and menu bar come back, BEFORE the other app, alert or panel opens; an agent's Sign In also
///   brings the cmux window forward with its terminal tab. The card shows that it waits (`wait`).
/// - Extended display: the other app's window is moved onto onboarding's display (cmux's own
///   Accessibility grant); without the grant onboarding moves to the display that window opened on.
/// - End: a stage window takes key again (a click on onboarding, Cmd-Tab back, the grant landing), the
///   awaited thing completes, the card's I'm Done, a stage change, or nothing took over within the bound.
@MainActor
final class ImmersiveStageHandoff: OnboardingHandoffPresenter {
    private weak var controller: ImmersiveOnboardingController?
    private(set) var state = OnboardingHandoffState()
    private var task: Task<Void, Never>?
    private var pendingRestoreTask: Task<Void, Never>?
    private var watchingStageKey = false
    private var stage: ImmersiveStage?
    /// The levels from before the stack stepped aside, put back on return without a layout.
    private var snapshot: StageLevelSnapshot?
    /// The display the stage left to follow a hand-off that opened on another one; it goes back on return.
    private var home: NSScreen?
    /// The stage must be laid out on return (it went back to its display, or the cmux window came forward).
    private var needsLayout = false
    /// How long another app, panel or alert may take to come in front before the stage comes back.
    static let leaveBoundMs = 4000

    var isIdle: Bool { state.isIdle }

    /// True while an awaited `router.during(...)` call (Touch ID, Keychain `runImport`, folder access
    /// `NSOpenPanel`) is still running. While awaited, neither a stray click on the stage nor the 4s
    /// `nothingTookOver` timeout may raise the stage back over the active prompt.
    var isAwaitingExternalPrompt: Bool {
        controller?.state.model.handoff.isAwaiting == true
    }

    func attach(_ controller: ImmersiveOnboardingController) {
        self.controller = controller
        controller.state.model.handoff.presenter = self
    }

    // MARK: OnboardingHandoffPresenter

    func handoffBegins(_ reason: OnboardingHandoffReason) {
        guard let controller, controller.isPresented else { return }
        pendingRestoreTask?.cancel()
        pendingRestoreTask = nil
        if state.begin(reason) == .yield { yieldLevels(appWindowToo: !reason.showsAppWindow) }
        if reason.showsAppWindow { showAppWindow() }
        publish()
        observeStageKey()
        task?.cancel()
        if HandoffWindowMover.isInApp(reason) {
            state.placed(.inApp)
            publish()
            if !isAwaitingExternalPrompt {
                task = Task { [weak self] in await self?.followInApp(reason) }
            }
            return
        }
        let screen = controller.resolveLockedStageScreen()
        task = Task { [weak self] in await self?.follow(reason, screen: screen) }
    }

    func handoffCompleted(_ reason: OnboardingHandoffReason) {
        // Bridge the 1-turn gap between Touch ID (`authorizePasswordRead`) completing and
        // `ImportStepModel.beginImport()` starting `runImport(...)` (which opens Keychain prompts
        // under `.passwordAuthorization`) so the stage never flashes above `.normal` in between.
        if reason == .passwordAuthorization, state.reason == .passwordAuthorization {
            pendingRestoreTask?.cancel()
            pendingRestoreTask = Task { [weak self] in
                await OnboardingClock.pause(milliseconds: 60, reason: "handoff-password-bridge")
                guard !Task.isCancelled, let self, !self.isAwaitingExternalPrompt else { return }
                self.pendingRestoreTask = nil
                guard self.controller?.hasOpenAuxiliaryPanelOrDialog() != true else { return }
                let endedReason = self.state.reason
                self.apply(self.state.completed(reason), endedReason: endedReason)
            }
            return
        }
        let endedReason = state.reason
        apply(state.completed(reason), endedReason: endedReason)
    }

    func handoffReturn() {
        guard !state.isIdle else { return }
        if isAwaitingExternalPrompt || controller?.hasOpenAuxiliaryPanelOrDialog() == true {
            return
        }
        let endedReason = state.reason
        apply(state.end(), endedReason: endedReason)
        FocusRoute(.person, "immersive handoff return").activateApp()
    }

    // MARK: Controller events

    /// cmux stopped being the active app (Cmd+Tab, Force Quit, Spotlight, clicking another app, or
    /// a system prompt). Drop the stage to `.normal` in place on every stage so system panels and
    /// other apps always appear cleanly in front; `refocused()` puts levels back in place on return
    /// without moving any window.
    func appResigned() {
        guard state.isIdle, let stage = controller?.state.stage else { return }
        controller?.syncPresentationOptions(for: stage)
        yieldLevels(appWindowToo: true)
    }

    /// A shared `CmuxDialogCenter` dialog (such as "Quit cmux?") opened while idle: drop the stage
    /// to `.normal` in place so the dialog sits cleanly on top without mutating its window level.
    func yieldForSharedDialog() {
        guard state.isIdle, let stage = controller?.state.stage else { return }
        controller?.syncPresentationOptions(for: stage)
        yieldLevels(appWindowToo: true)
    }

    /// Called by every layout: a stage change ends non-awaited hand-offs (the person moved on).
    /// An in-flight awaited prompt (Touch ID, Keychain, NSOpenPanel) stays yielded so it is never buried.
    func stageChanged(to stage: ImmersiveStage) {
        defer { self.stage = stage }
        guard let previous = self.stage, previous != stage else { return }
        if isAwaitingExternalPrompt {
            snapshot = nil
            return
        }
        snapshot = nil
        goHome()
        needsLayout = false // this is the layout
        guard state.end() == .restore else { return }
        tearDown()
    }

    func stop() {
        snapshot = nil
        home = nil
        needsLayout = false
        _ = state.end()
        tearDown()
        stage = nil
    }

    /// Keys go to onboarding's local key monitor only while no awaited prompt or auxiliary dialog/panel
    /// is open, and only for events aimed at a stage window (or the featured app window while idle).
    func stageTakesKeys(_ event: NSEvent) -> Bool {
        guard let controller else { return state.isIdle || event.window is ImmersiveStageWindow }
        if isAwaitingExternalPrompt || controller.hasOpenAuxiliaryPanelOrDialog() {
            return false
        }
        if state.isIdle {
            guard let window = event.window else { return true }
            return window is ImmersiveStageWindow || window === controller.featuredAppWindow
        }
        return event.window is ImmersiveStageWindow
    }

    // MARK: Levels

    private var stageWindows: [NSWindow] {
        guard let c = controller else { return [] }
        let windows: [NSWindow?] = [c.backdropWindow, c.inputShieldWindow, c.clickBlockerWindow, c.sidebarHeaderBlockerWindow,
                                    c.sidebarBottomBlockerWindow, c.tourTopWindow, c.tourBottomWindow, c.coachmarkWindow,
                                    c.calculatorDemoWindow, c.overlayWindow]
        return windows.compactMap(\.self)
    }

    /// Every stage window to `.normal` in bottom-to-top `StageLayer` order so relative visual layering
    /// stays intact while whatever activates next (Force Quit, Spotlight, Keychain, another app) opens on top.
    private func yieldLevels(appWindowToo: Bool) {
        guard let controller else { return }
        if snapshot == nil {
            snapshot = StageLevelSnapshot(stageWindows + [controller.featuredAppWindow].compactMap(\.self), stage: controller.state.stage,
                                          screenFrame: controller.lockedStageScreenFrame)
        }
        controller.syncPresentationOptions(for: controller.state.stage)
        controller.syncOnboardingActionLock(active: false)
        if let backdrop = controller.backdropWindow, backdrop.level != .normal {
            backdrop.level = .normal
        }
        if appWindowToo, let app = controller.featuredAppWindow {
            let resting = controller.savedAppWindowLevel ?? .normal
            if app.level != resting { app.level = resting }
        }
        let aboveApp: [NSWindow?] = [
            controller.inputShieldWindow, controller.clickBlockerWindow, controller.sidebarHeaderBlockerWindow,
            controller.sidebarBottomBlockerWindow, controller.tourTopWindow, controller.tourBottomWindow,
            controller.coachmarkWindow, controller.calculatorDemoWindow, controller.overlayWindow,
        ]
        for window in aboveApp.compactMap(\.self) where window.level != .normal {
            window.level = .normal
        }
    }

    /// An agent's Sign In types its login into a terminal tab of the cmux window: that window shows,
    /// in front and key, while the stage waits behind it.
    private func showAppWindow() {
        guard let controller, let app = controller.featuredAppWindow else { return }
        controller.theater.prepareAppWindowForHandoff(app)
        controller.opticalScaler.setTreeAlpha(1, window: app)
        app.ignoresMouseEvents = false
        app.level = controller.savedAppWindowLevel ?? .normal
        FocusRoute(.person, "immersive handoff app window").activateApp()
        FocusRoute(.person, "immersive handoff app window").makeKey(app, front: true)
    }

    // MARK: Ending

    private func apply(_ effect: OnboardingHandoffState.Effect, endedReason: OnboardingHandoffReason?) {
        guard effect == .restore else { return }
        tearDown()
        if endedReason?.showsAppWindow == true { snapshot = nil; needsLayout = true } // the cmux window came forward: the layout hides it
        goHome()
        // Inactive: the next activation puts the stage back (`refocused`).
        guard let controller, controller.isPresented, NSApp.isActive, !refocused() else { return }
        controller.applyWindowLayout(stage: controller.state.stage, beat: controller.state.tourBeat)
    }

    /// cmux is active again (or a hand-off ended while it is): true when the stage is back as it was, its
    /// levels restored in place, so the caller lays nothing out (a refocus never moves a window). False when
    /// the stage or its display changed since it stepped aside, or the cmux window came forward: lay it out.
    func refocused() -> Bool {
        guard state.isIdle, let controller else { return true }
        if controller.hasOpenAuxiliaryPanelOrDialog() { return true }
        if needsLayout {
            needsLayout = false
            snapshot = nil
            return false
        }
        guard let saved = snapshot else {
            controller.syncPresentationOptions(for: controller.state.stage)
            controller.syncOnboardingActionLock(active: true)
            controller.restoreCardStageKeyFocusIfNeeded()
            return true
        }
        snapshot = nil
        guard saved.isCurrent(stage: controller.state.stage, screenFrame: controller.resolveLockedStageScreen()?.frame) else { return false }
        controller.syncPresentationOptions(for: controller.state.stage)
        controller.syncOnboardingActionLock(active: true)
        controller.theater.restackChildren(controller: controller)
        controller.restoreCardStageKeyFocusIfNeeded()
        return true
    }

    /// Screen parameters changed: true when the stage's display moved, resized, changed Retina scale,
    /// or was disconnected, not merely when the Dock or menu bar toggled on another display.
    func stageScreenChanged() -> Bool {
        guard let controller else { return false }
        let previousScreen = controller.lockedStageScreen
        let previousFrame = controller.lockedStageScreenFrame
        let previousScale = controller.lockedStageScreenScale
        let screenDisconnected = previousScreen.map { locked in !NSScreen.screens.contains(where: { $0 === locked }) } ?? true
        let resolved = controller.resolveLockedStageScreen()
        return screenDisconnected
            || previousFrame == nil
            || resolved?.frame != previousFrame
            || resolved?.visibleFrame != controller.theater.layoutVisibleFrame
            || resolved?.backingScaleFactor != previousScale
    }

    private func tearDown() {
        task?.cancel()
        task = nil
        pendingRestoreTask?.cancel()
        pendingRestoreTask = nil
        watchingStageKey = false
        for window in stageWindows { (window as? ImmersiveStageWindow)?.onBecomeKey = nil }
        publish()
    }

    private func publish() {
        controller?.state.model.handoff.wait = state.wait
    }

    /// A stage window taking key is the person back on onboarding.
    private func observeStageKey() {
        guard !watchingStageKey else { return }
        watchingStageKey = true
        for window in stageWindows {
            (window as? ImmersiveStageWindow)?.onBecomeKey = { [weak self] in
                guard let self, self.watchingStageKey else { return }
                self.handleStageWindowBecameKey()
            }
        }
    }

    private func handleStageWindowBecameKey() {
        guard !state.isIdle, let controller else { return }
        // Never raise the stage back over an in-flight awaited prompt (Touch ID, Keychain, NSOpenPanel)
        // or over any currently open cmux dialog, sheet, or file picker.
        if isAwaitingExternalPrompt || controller.hasOpenAuxiliaryPanelOrDialog() {
            return
        }
        // Multi-step in-app flows (`importFiles`, `passwordCSV`) briefly return key to `overlayWindow`
        // between Dialog 1, Dialog 2, and the file picker. Debounce before restoring so the stage stays
        // yielded while the next step opens on the following turn.
        if let reason = state.reason, HandoffWindowMover.isInApp(reason) {
            pendingRestoreTask?.cancel()
            pendingRestoreTask = Task { [weak self] in
                await OnboardingClock.pause(milliseconds: 300, reason: "handoff-inapp-step-bridge")
                guard !Task.isCancelled, let self, let controller = self.controller else { return }
                self.pendingRestoreTask = nil
                guard !self.state.isIdle,
                      !self.isAwaitingExternalPrompt,
                      NSApp.isActive,
                      !controller.hasOpenAuxiliaryPanelOrDialog(),
                      NSApp.keyWindow is ImmersiveStageWindow else { return }
                let endedReason = self.state.reason
                self.apply(self.state.stageTookKey(), endedReason: endedReason)
            }
            return
        }
        let endedReason = state.reason
        apply(state.stageTookKey(), endedReason: endedReason)
    }

    // MARK: Placement

    /// Non-awaited in-app dialog and file-picker hand-offs (`importFiles`, `passwordCSV`): never move
    /// the stage across displays, and never restore while a cmux dialog, sheet, or file picker is open.
    private func followInApp(_ reason: OnboardingHandoffReason) async {
        await OnboardingClock.pause(milliseconds: Self.leaveBoundMs, reason: "handoff-inapp-bound")
        guard !Task.isCancelled, let controller else { return }
        guard !isAwaitingExternalPrompt, !controller.hasOpenAuxiliaryPanelOrDialog() else { return }
        let key = NSApp.keyWindow
        let stageKey = key == nil || key is ImmersiveStageWindow || (key === controller.featuredAppWindow && !reason.showsAppWindow)
        let endedReason = state.reason
        apply(state.nothingTookOver(appActive: NSApp.isActive, stageKey: stageKey), endedReason: endedReason)
    }

    /// Waits for the hand-off's window, brings it onto onboarding's display (or onboarding onto its
    /// display), then restores the stage if nothing took over within the bound.
    private func follow(_ reason: OnboardingHandoffReason, screen: NSScreen?) async {
        let started = ContinuousClock.now
        let placement = await HandoffWindowMover.place(reason, on: screen, timeoutMs: Self.leaveBoundMs)
        guard !Task.isCancelled, let controller else { return }
        if case .other(let target) = placement {
            followDisplay(target, reason: reason)
        } else {
            state.placed(placement.value)
        }
        publish()
        let elapsed = started.duration(to: .now).components
        let elapsedMs = Int(elapsed.seconds) * 1000 + Int(elapsed.attoseconds / 1_000_000_000_000_000)
        await OnboardingClock.pause(milliseconds: Self.leaveBoundMs - elapsedMs, reason: "handoff-bound")
        guard !Task.isCancelled else { return }
        guard !isAwaitingExternalPrompt, !controller.hasOpenAuxiliaryPanelOrDialog() else { return }
        // Nothing took over: cmux is still active and no panel or window of the hand-off has key (no key window, a
        // stage window, or the cmux window when the hand-off did not bring it forward).
        let key = NSApp.keyWindow
        let stageKey = key == nil || key is ImmersiveStageWindow || (key === controller.featuredAppWindow && !reason.showsAppWindow)
        let endedReason = state.reason
        apply(state.nothingTookOver(appActive: NSApp.isActive, stageKey: stageKey), endedReason: endedReason)
    }

    /// The hand-off's window is on another display and cmux cannot move it (macOS placed it: a TCC alert,
    /// System Settings before cmux has Accessibility, the default browser): onboarding never fights macOS,
    /// it moves there and goes back to its own display when the person returns (`goHome`). Not for an
    /// agent's Sign In, whose terminal tab stays with the cmux window on onboarding's display.
    private func followDisplay(_ target: NSScreen, reason: OnboardingHandoffReason) {
        guard let controller, !reason.showsAppWindow else { return state.placed(.otherDisplay) }
        if home == nil { home = controller.resolveLockedStageScreen() }
        controller.theater.customOrigin = nil; controller.lockedStageScreen = target; controller.lockedStageScreenFrame = target.frame
        snapshot = nil
        controller.applyWindowLayout(stage: controller.state.stage, beat: controller.state.tourBeat)
        state.placed(.followed)
    }

    /// The hand-off ended: a stage that followed it to another display goes back to its own.
    private func goHome() {
        guard let home, let controller else { return }
        self.home = nil
        guard NSScreen.screens.contains(where: { $0 === home }) else { return }
        controller.theater.customOrigin = nil; controller.lockedStageScreen = home; controller.lockedStageScreenFrame = home.frame
        snapshot = nil
        needsLayout = true
    }

    // MARK: Debug

    /// `debug.onboarding` `handoff`: the route a step takes, then System Settings' pane with no grant asked.
    func debugBegin(_ reason: OnboardingHandoffReason) {
        controller?.state.model.handoff.begin(reason)
        guard let url = HandoffWindowMover.settingsURL(reason) else { return }
        _ = NSWorkspace.shared.openInForeground(url)
    }

    var debugStatus: [String: String] {
        var status = ["reason": state.reason?.rawValue ?? "none", "placement": state.placement.rawValue,
                      "floats": "\(controller?.shouldFloatAboveDock ?? false)", "screen": controller?.resolveLockedStageScreen()?.localizedName ?? "?"]
        for window in stageWindows + [controller?.featuredAppWindow].compactMap(\.self) {
            status["window.\(window.windowNumber)"] = "level=\(window.level.rawValue) visible=\(window.isVisible) key=\(window.isKeyWindow)"
        }
        return status
    }
}
