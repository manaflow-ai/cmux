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
    private var watchingStageKey = false
    private var stage: ImmersiveStage?
    /// The levels from before the stack stepped aside, put back on return without a layout.
    private var snapshot: StageLevelSnapshot?
    /// The display the stage left to follow a hand-off that opened on another one; it goes back on return.
    private var home: NSScreen?
    /// The stage must be laid out on return (it went back to its display, or the cmux window came forward).
    private var needsLayout = false
    /// Another app's window the hand-off moved onto onboarding's display; it goes back when the hand-off ends.
    private var moved: HandoffMovedWindow?
    /// How long another app, panel or alert may take to come in front before the stage comes back.
    static let leaveBoundMs = 4000

    var isIdle: Bool { state.isIdle }

    func attach(_ controller: ImmersiveOnboardingController) {
        self.controller = controller
        controller.state.model.handoff.presenter = self
    }

    // MARK: OnboardingHandoffPresenter

    func handoffBegins(_ reason: OnboardingHandoffReason) {
        guard let controller, controller.isPresented else { return }
        if state.begin(reason) == .yield { yieldLevels(appWindowToo: !reason.showsAppWindow) }
        if reason.showsAppWindow { showAppWindow() }
        publish()
        observeStageKey()
        task?.cancel()
        let screen = controller.resolveLockedStageScreen()
        task = Task { [weak self] in await self?.follow(reason, screen: screen) }
    }

    func handoffCompleted(_ reason: OnboardingHandoffReason) {
        apply(state.completed(reason))
    }

    func handoffReturn() {
        guard !state.isIdle else { return }
        apply(state.end())
        FocusRoute(.person, "immersive handoff return").activateApp()
    }

    // MARK: Controller events

    /// cmux stopped being the active app. Mid hand-off the stack is already aside; reordering it now
    /// would raise it over System Settings and the alert again. With no hand-off, Permissions, Import,
    /// Pricing Wall and Cloud still drop to `.normal` (Keychain sheets, browser checkout, a click on another display).
    func appResigned() {
        guard state.isIdle, let stage = controller?.state.stage, [.permissions, .importData, .pricingWall, .cloud].contains(stage) else { return }
        controller?.syncPresentationOptions(for: stage)
        yieldLevels(appWindowToo: true)
    }

    /// Called by every layout: a stage change ends the hand-off (the person moved on).
    func stageChanged(to stage: ImmersiveStage) {
        defer { self.stage = stage }
        guard let previous = self.stage, previous != stage else { return }
        snapshot = nil
        goHome()
        needsLayout = false // this is the layout
        guard state.end() == .restore else { return }
        tearDown()
    }

    func stop() {
        snapshot = nil
        goHome() // a walk ending mid hand-off restores the window against its own display, not the one it followed to
        needsLayout = false
        _ = state.end()
        tearDown()
        stage = nil
    }

    /// Keys go to onboarding's local key monitor only while no hand-off runs or they are aimed at a
    /// stage window: the agent's login in the cmux window's terminal tab gets its typing and Return.
    func stageTakesKeys(_ event: NSEvent) -> Bool {
        state.isIdle || event.window is ImmersiveStageWindow
    }

    // MARK: Levels

    private var stageWindows: [NSWindow] {
        guard let c = controller else { return [] }
        let windows: [NSWindow?] = [c.backdropWindow, c.inputShieldWindow, c.clickBlockerWindow, c.sidebarHeaderBlockerWindow,
                                    c.sidebarBottomBlockerWindow, c.tourTopWindow, c.tourBottomWindow, c.coachmarkWindow, c.overlayWindow]
        return windows.compactMap(\.self)
    }

    /// Every stage window to `.normal` in place: whatever activates next opens over the stage.
    private func yieldLevels(appWindowToo: Bool) {
        guard let controller else { return }
        if snapshot == nil {
            snapshot = StageLevelSnapshot(stageWindows + [controller.featuredAppWindow].compactMap(\.self), stage: controller.state.stage,
                                          screenFrame: controller.lockedStageScreenFrame)
        }
        controller.syncPresentationOptions(for: controller.state.stage)
        for window in stageWindows where window.level != .normal { window.level = .normal }
        if appWindowToo, let app = controller.featuredAppWindow, controller.state.stage != .splash {
            let resting = controller.savedAppWindowLevel ?? .normal
            if app.level != resting { app.level = resting }
        }
    }

    /// An agent's Sign In types its login into a terminal tab of the cmux window: that window shows,
    /// in front and key, while the stage waits behind it.
    private func showAppWindow() {
        guard let controller, let app = controller.featuredAppWindow else { return }
        controller.opticalScaler.setTreeAlpha(1, window: app)
        app.ignoresMouseEvents = false
        app.level = controller.savedAppWindowLevel ?? .normal
        FocusRoute(.person, "immersive handoff app window").activateApp()
        FocusRoute(.person, "immersive handoff app window").makeKey(app, front: true)
    }

    // MARK: Ending

    private func apply(_ effect: OnboardingHandoffState.Effect) {
        guard effect == .restore else { return }
        let reason = state.reason
        tearDown()
        if reason?.showsAppWindow == true { snapshot = nil; needsLayout = true } // the cmux window came forward: the layout hides it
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
        if needsLayout {
            needsLayout = false
            snapshot = nil
            return false
        }
        guard let saved = snapshot else {
            controller.syncPresentationOptions(for: controller.state.stage)
            return true
        }
        snapshot = nil
        guard saved.isCurrent(stage: controller.state.stage, screenFrame: controller.resolveLockedStageScreen()?.frame) else { return false }
        controller.syncPresentationOptions(for: controller.state.stage)
        saved.restore()
        return true
    }

    /// Screen parameters changed: true only when the stage's display itself changed (moved, resized, gone),
    /// not for the Dock or menu bar showing on another display.
    func stageScreenChanged() -> Bool {
        guard let controller else { return false }
        let before = controller.lockedStageScreenFrame
        return before == nil || controller.resolveLockedStageScreen()?.frame != before
    }

    private func tearDown() {
        task?.cancel()
        task = nil
        if let moved { self.moved = nil; Task { await HandoffWindowAX.moveBack(moved) } } // task-owner: one AX move, bounded by its messaging timeout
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
                self.apply(self.state.stageTookKey())
            }
        }
    }

    // MARK: Placement

    /// Waits for the hand-off's window, brings it onto onboarding's display (or onboarding onto its
    /// display), then restores the stage if nothing took over within the bound.
    private func follow(_ reason: OnboardingHandoffReason, screen: NSScreen?) async {
        let started = ContinuousClock.now
        let placement = await HandoffWindowMover.place(reason, on: screen, timeoutMs: Self.leaveBoundMs)
        guard !Task.isCancelled, let controller else { return }
        if case .other(let target) = placement {
            followDisplay(target, reason: reason)
        } else if case .moved(let window) = placement {
            moved = window
            state.placed(.moved)
        } else {
            state.placed(placement.value)
        }
        publish()
        let elapsed = started.duration(to: .now).components
        let elapsedMs = Int(elapsed.seconds) * 1000 + Int(elapsed.attoseconds / 1_000_000_000_000_000)
        await OnboardingClock.pause(milliseconds: Self.leaveBoundMs - elapsedMs, reason: "handoff-bound")
        guard !Task.isCancelled else { return }
        // Nothing took over: cmux is still active and no panel or window of the hand-off has key (no key window, a
        // stage window, or the cmux window when the hand-off did not bring it forward).
        let key = NSApp.keyWindow
        let stageKey = key == nil || key is ImmersiveStageWindow || (key === controller.featuredAppWindow && !reason.showsAppWindow)
        apply(state.nothingTookOver(appActive: NSApp.isActive, stageKey: stageKey))
    }

    /// The hand-off's window is on another display and cmux cannot move it (macOS placed it: a TCC alert,
    /// System Settings before cmux has Accessibility, the default browser): onboarding never fights macOS,
    /// it moves there and goes back to its own display when the person returns (`goHome`). Not for an
    /// agent's Sign In, whose terminal tab stays with the cmux window on onboarding's display.
    private func followDisplay(_ target: NSScreen, reason: OnboardingHandoffReason) {
        guard let controller, !reason.showsAppWindow else { return state.placed(.otherDisplay) }
        if home == nil { home = controller.resolveLockedStageScreen() }
        controller.lockedStageScreen = target
        controller.lockedStageScreenFrame = target.frame
        snapshot = nil
        controller.applyWindowLayout(stage: controller.state.stage, beat: controller.state.tourBeat)
        state.placed(.followed)
    }

    /// The hand-off ended: a stage that followed it to another display goes back to its own.
    private func goHome() {
        guard let home, let controller else { return }
        self.home = nil
        guard NSScreen.screens.contains(where: { $0 === home }) else { return }
        controller.lockedStageScreen = home
        controller.lockedStageScreenFrame = home.frame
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
