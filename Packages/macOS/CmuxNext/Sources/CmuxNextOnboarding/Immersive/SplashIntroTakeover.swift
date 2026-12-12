import AppKit
import CmuxNextPages
import CmuxNextWakeups
import QuartzCore

/// The Splash intro's first seconds on the app's side. The opening terminal plays the intro's first part
/// itself (``startLeadIn()``), the launch waits for the Splash page's start (``holdLaunch(upTo:_:)``), and
/// the page, which joined the terminal's timeline unseen, takes the terminal's place in one frame
/// (``takeOver(atLimit:waitsForRealWindow:)``). ``ImmersiveOnboardingController`` owns one.
@MainActor
final class SplashIntroTakeover {
    private weak var controller: ImmersiveOnboardingController?
    /// The Splash page runs the intro's timeline (on screen, or about to take the opening terminal's place).
    private(set) var hasPage = false
    /// The rest of the app's launch, held until the Splash page begins its intro.
    private var launchResume: (@MainActor () -> Void)?
    private let launchRelease = DemandTimer(owner: "ImmersiveOnboarding.introRelease")
    private let launchLimit = DemandTimer(owner: "ImmersiveOnboarding.introHold")
    private let showLimit = DemandTimer(owner: "ImmersiveOnboarding.introShowLimit")
    /// From the intro's start to the launch's resume.
    private static let launchLead: Duration = .milliseconds(40)
    /// The page asked for the opening terminal's place and waits for the real window's preparation.
    private var waitsForRealWindow = false
    /// The page was told to show its stage, and the frame that shows it is not on screen yet.
    private var awaitsFrame = false
    /// How long the takeover waits for the real window's preparation, whose work holds the page's frames.
    private static let calmWaitMs = 1200
    private var didLogPageBoot = false

    /// Takes the Splash page's messages about its intro from `controller`'s state.
    func attach(to controller: ImmersiveOnboardingController) {
        self.controller = controller
        let timeline = controller.state.splashIntro
        timeline.onMounted = { [weak self] showsNow in self?.pageMounted(showsNow: showsNow) }
        timeline.onShown = { [weak self] in self?.takeOver(atLimit: false) }
        timeline.onPageBooted = { [weak self] in
            guard let self, let controller = self.controller, controller.isPresented, !self.didLogPageBoot else { return }
            self.didLogPageBoot = true
            controller.logSplashTiming("pageBoot")
        }
    }

    /// A new presentation starts: nothing of the last intro stays.
    func reset() {
        waitsForRealWindow = false
        awaitsFrame = false
        hasPage = false
        didLogPageBoot = false
        controller?.state.splashIntro.reset()
    }

    /// The walk closes: a held launch goes on.
    func dismissed() {
        resumeLaunch()
        controller?.state.splashIntro.endLeadIn()
        showLimit.cancel()
    }

    /// The walk left Splash. The opening terminal's intro is over: a later Splash page starts its own timeline.
    func leftSplash() {
        controller?.state.splashIntro.endLeadIn()
        showLimit.cancel()
        waitsForRealWindow = false
        awaitsFrame = false
    }

    /// The real window's preparation ended: a takeover that waited for it goes on.
    func realWindowReady() {
        if waitsForRealWindow { takeOver(atLimit: false, waitsForRealWindow: false) }
    }

    // MARK: The launch's hold

    /// Runs `body`, the rest of the app's launch, when the Splash page has begun its intro, or after
    /// `milliseconds` at most; at once when no Splash intro is about to start. The launch's heavy work
    /// waits here, so the page loads and starts on a free main thread; the intro then plays in the page's
    /// and the audio engine's own processes and threads.
    func holdLaunch(upTo milliseconds: Int, _ body: @escaping @MainActor () -> Void) {
        guard let controller, controller.isPresented, controller.state.stage == .splash, !hasPage, launchResume == nil else { return body() }
        launchResume = body
        launchLimit.schedule(after: .milliseconds(milliseconds), reason: "introHold") { @MainActor [weak self] in
            self?.resumeLaunch()
        }
    }

    private func resumeLaunch() {
        guard let body = launchResume else { return }
        launchResume = nil
        launchLimit.cancel()
        launchRelease.cancel()
        controller?.logSplashTiming(hasPage ? "launchResumed" : "launchResumedAtLimit")
        body()
    }

    // MARK: The opening terminal's part

    /// Plays the intro's first part in the opening terminal while the Splash page loads and the launch runs:
    /// the wake chord, the prompt, the typed command with its key sounds and the printed banner
    /// (``SplashIntroLeadIn``), from a start time the page then joins (`splashIntroMounted`). The render
    /// server and the audio thread play it, so the busy main thread of a first launch holds no frame and
    /// no sound of it.
    func startLeadIn() {
        guard let controller, controller.state.stage == .splash, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let lead = 0.08
        let epochMs = (Date().timeIntervalSince1970 + lead) * 1000
        controller.backdropContainerView?.startOpeningTerminalWake(at: CACurrentMediaTime() + lead)
        controller.state.splashIntro.leadInEpochMs = epochMs
        controller.state.sound.scheduleSplashCues(SplashIntroLeadIn.cues, epochMs: epochMs)
        controller.logSplashTiming("leadIn")
    }

    // MARK: The page's part

    private func pageMounted(showsNow: Bool) {
        guard let controller else { return }
        controller.logSplashTiming("introMounted")
        if let zero = controller.state.splashIntro.epochMs, controller.splashPresentStart > 0 {
            controller.splashTimingLines.append("introZero=\(Int(zero - (controller.splashPresentStart + kCFAbsoluteTimeIntervalSince1970) * 1000))ms")
        }
        hasPage = true
        // The launch resumes a moment after this, not in this turn: the page first gets its answer and
        // draws its next frames, then the launch takes the main thread.
        if launchResume != nil {
            launchRelease.schedule(after: Self.launchLead, reason: "introRelease") { @MainActor [weak self] in
                self?.resumeLaunch()
            }
        }
        guard !showsNow else { return showPage() }
        // A page that joins the opening terminal's intro keeps its stage clear and draws unseen under the
        // terminal's text. It asks for the terminal's place when the timeline reaches the takeover
        // (`onShown`); this limit covers a page that does not ask.
        if controller.state.stage == .splash { controller.overlayWindow?.alphaValue = 1 }
        let showAtMs = (controller.state.splashIntro.epochMs ?? 0) + SplashIntroLeadIn.pageShowAtMs
        let waitMs = max(100, Int(showAtMs - Date().timeIntervalSince1970 * 1000) + 500)
        showLimit.schedule(after: .milliseconds(waitMs), reason: "introShowLimit") { @MainActor [weak self] in
            // A page that asked in the meantime has its own limit (the wait for the real window).
            guard let self, !self.waitsForRealWindow else { return }
            self.takeOver(atLimit: true)
        }
    }

    /// The Splash page takes the opening terminal's place: its intro is on screen from here.
    private func showPage() {
        guard let controller else { return }
        controller.hasReceivedSplashIntroMounted = true
        showLimit.cancel()
        guard controller.state.stage == .splash, let overlay = controller.overlayWindow else {
            controller.backdropContainerView?.setOpeningTerminalVisible(false, animated: false)
            return
        }
        // `SplashOpeningTerminalView` and `.imm-bb-intro-terminal` are pixel-identical `v74`
        // terminals, so snap `overlayWindow` to alpha 1 and hide the native backing view in
        // one single atomic transaction with zero 120ms lag.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlay.alphaValue = 1
        controller.backdropContainerView?.setOpeningTerminalVisible(false, animated: false)
        CATransaction.commit()
        startPreviewPrewarm(controller)
    }

    /// The real window's preparation starts now, not at its fallback time.
    private func startPreviewPrewarm(_ controller: ImmersiveOnboardingController) {
        controller.splashPrewarmFallbackTask?.cancel()
        controller.splashPrewarmFallbackTask = nil
        if controller.state.stage == .splash { controller.state.prewarmSplashPreviewIfNeeded() }
    }

    /// The Splash page, which joined the opening terminal's intro, takes the terminal's place: the page
    /// shows its stage and the terminal goes, both in the frame that brings the page's stage on screen.
    private func takeOver(atLimit: Bool, waitsForRealWindow waits: Bool = true) {
        guard let controller, !controller.hasReceivedSplashIntroMounted else { return }
        if !atLimit, waits, !controller.state.isSplashRealWindowReady {
            // The real window's preparation keeps the main thread busy, and the page's frames need that
            // thread. The opening terminal's cursor does not: it keeps the screen until the preparation
            // ends, and the page waits on the same banner under it.
            guard !waitsForRealWindow else { return }
            waitsForRealWindow = true
            controller.logSplashTiming("introTakeoverWaits")
            showLimit.schedule(after: .milliseconds(Self.calmWaitMs), reason: "introCalmLimit") { @MainActor [weak self] in
                self?.takeOver(atLimit: true)
            }
            return
        }
        waitsForRealWindow = false
        controller.hasReceivedSplashIntroMounted = true
        showLimit.cancel()
        controller.logSplashTiming(atLimit ? "introTakeoverAtLimit" : "introTakeover")
        startPreviewPrewarm(controller)
        awaitsFrame = true
        guard controller.state.stage == .splash, let page = controller.overlayPage else { return finishTakeover() }
        controller.overlayWindow?.alphaValue = 1
        PageFrameHandoff.evaluate("window.__cmuxSplashReveal && window.__cmuxSplashReveal();", in: page, thenWithItsFrame: { [weak self] in
            self?.finishTakeover()
        })
        // The page's frame normally comes within a few frames. A view that presents no frame (a hidden app)
        // would keep the terminal up and the page's timeline held: this limit ends the takeover without it.
        showLimit.schedule(after: .milliseconds(300), reason: "introTakeoverFrameLimit") { @MainActor [weak self] in
            self?.finishTakeover()
        }
    }

    /// The frame with the page's stage is on screen (or its limit passed): the terminal goes, and the
    /// page's timeline goes on.
    private func finishTakeover() {
        guard awaitsFrame else { return }
        awaitsFrame = false
        showLimit.cancel()
        controller?.backdropContainerView?.setOpeningTerminalVisible(false, animated: false)
        controller?.logSplashTiming("introShown")
        resumeJoinedIntro()
    }

    /// The page is on screen in the terminal's place, on the printed banner. Its timeline goes on from
    /// here: in time, it never stopped; late (a busy launch held this turn), the page waited on the banner
    /// (``SplashIntroLeadIn/pageHoldAtMs``), and the timeline's zero moves by that wait. The page's cues
    /// start on the same zero, so the text breaks apart with its sound however late this turn runs.
    private func resumeJoinedIntro() {
        guard let controller else { return }
        let timeline = controller.state.splashIntro
        let cues = timeline.joinCues
        timeline.joinCues = []
        guard controller.isPresented, controller.state.stage == .splash, let epochMs = timeline.epochMs else { return }
        let nowMs = Date().timeIntervalSince1970 * 1000
        let heldMs = max(0, (nowMs - epochMs + SplashIntroLeadIn.pageResumeLeadMs - SplashIntroLeadIn.pageHoldAtMs).rounded())
        timeline.epochMs = epochMs + heldMs
        controller.state.sound.scheduleSplashCues(cues, epochMs: epochMs + heldMs, joining: true)
        controller.overlayPage?.evaluate("window.__cmuxSplashResume && window.__cmuxSplashResume(\(Int(heldMs)));")
        controller.splashTimingLines.append("introHeld=\(Int(heldMs))ms")
        controller.logSplashTiming("introResumed")
    }
}
