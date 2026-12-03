import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// Signed out: the cmux wordmark in the middle (`WelcomeGlide`), the sign-in rows (system glass)
/// and the legal line at the bottom. No feature copy.
///
/// On a cold launch it plays a 2.4 s intro on one clock: the launch mark dissolves while the
/// buttons come up from 35% (usable at once), and the wordmark's cursor blinks, types "cmux" and
/// flies home as the chevron. Afterwards nothing moves. After a sign-out it shows settled. At
/// accessibility text sizes the labels wrap and the page scrolls when it has to.
public struct WelcomeScreen: View {
    let session: any SessionService
    private let intro: WelcomeIntroClock
    @State private var showsEmail = SessionLaunchArguments.opensEmailSheet
    /// The intro has started (the scene is active).
    @State private var started: Bool
    /// The timeline runs while the intro plays. Only `runClock` writes it.
    @State private var animating = true
    /// The provider whose sign-in is running.
    @State private var busy: SignInMethod?
    /// A failed sign-in's one line.
    @State private var failure: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    public init(session: any SessionService) {
        self.init(session: session, intro: .process)
    }

    init(session: any SessionService, intro: WelcomeIntroClock) {
        self.session = session
        self.intro = intro
        // The clock outlives this view: a welcome rebuilt mid-intro picks it up where it is
        // instead of replaying or skipping to the end.
        intro.welcomeWillShow()
        _started = State(initialValue: intro.hasStarted)
    }

    public var body: some View {
        TimelineView(.animation(paused: !animating)) { context in
            content(t: intro.time(at: context.date))
        }
        .sheet(isPresented: $showsEmail) {
            EmailSignInSheet(session: session)
        }
        .task(id: started) { await runClock() }
        // Leaving the welcome (signed in) ends the intro; a later sign-out shows it settled.
        .onDisappear { intro.settle() }
    }

    private func content(t rawT: Double) -> some View {
        typealias E = IntroEase
        // Reduce Motion: everything crossfades into its settled state.
        let fade = reduceMotion ? E.seg(rawT, 0, WelcomeMotion.reducedFade) : 1
        let t = reduceMotion ? .infinity : rawT
        // The buttons and legal line are at 35% on the first frame and reach 100% together in
        // 0.22 s: no stagger, no rise. Until the intro starts, the welcome is the launch screen:
        // the 72 pt mark alone (iOS is still crossfading its launch screen into it).
        let rest = WelcomeMotion.controlsStartOpacity
        let controls = !intro.showsControls ? 0 : reduceMotion ? fade : rest + (1 - rest) * E.out(E.seg(t, 0, WelcomeMotion.controlsFade))
        return ZStack {
            Palette.bg.color.ignoresSafeArea()
            ViewThatFits(in: .vertical) {
                // Fits: the wordmark centers in the space above the buttons.
                column(t: t, fade: fade, controls: controls, fills: true)
                // Larger text: the same column, scrolling.
                ScrollView {
                    column(t: t, fade: fade, controls: controls, fills: false)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            launchMark(t: rawT)
        }
        .onChange(of: scenePhase, initial: true) { _, _ in startIntroIfReady() }
    }

    private func column(t: Double, fade: Double, controls: Double, fills: Bool) -> some View {
        VStack(spacing: 0) {
            if fills { Spacer(minLength: Spacing.xxl) }
            WelcomeGlide(t: t)
                .opacity(fade)
                // Optical center: a little above the middle of the free space.
                .offset(y: fills ? -WelcomeSizing.wordmarkLift : 0)
                .padding(.vertical, fills ? 0 : Spacing.xxxl)
            if fills { Spacer(minLength: WelcomeSizing.wordmarkToButtons) }
            SignInButtons(methods: session.methods, busy: busy, choose: choose)
                .opacity(controls)
                .overlay(alignment: .top) { errorLine }
                .padding(.horizontal, Spacing.xl)
            legal
                .opacity(controls)
                .padding(.top, Spacing.l)
                .padding(.bottom, Spacing.s)
        }
    }

    /// The launch screen's mark (72 pt, centered, the app icon's gradient) on the first frame.
    /// It dissolves where it is (shrinking a little) while the wordmark's cursor starts to blink;
    /// Reduce Motion crossfades it out.
    private func launchMark(t: Double) -> some View {
        typealias E = IntroEase
        return GeometryReader { proxy in
            let center = CGPoint(x: proxy.size.width / 2, y: proxy.size.height / 2)
            let dissolve = reduceMotion ? E.seg(t, 0, WelcomeMotion.reducedFade) : E.out(E.seg(t, 0, WelcomeMotion.markDissolve))
            CmuxLogoMark(chevronHeight: WelcomeSizing.launchMark)
                .scaleEffect(reduceMotion ? 1 : 1 - WelcomeMotion.markShrink * dissolve)
                .position(center)
                .opacity(1 - dissolve)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Starts the intro clock once the scene is active. The hold on the launch frame is part of
    /// the intro's own frame clock (it advances with rendered frames), not a sleep.
    private func startIntroIfReady() {
        if scenePhase == .active { intro.startIfIdle() }
        if !started, intro.hasStarted { started = true }
    }

    /// Stops the timeline when the intro settles; after that the welcome is still. The wait is on
    /// the clock the intro already runs on.
    private func runClock() async {
        guard started else { return }
        let clock = ContinuousClock()
        let end = reduceMotion ? WelcomeMotion.reducedSettle : WelcomeGlide.entranceDuration + WelcomeMotion.settleMargin
        while let t = intro.t, t < end {
            try? await clock.sleep(for: .seconds(end - t))
            guard !Task.isCancelled else { return }
        }
        animating = false
        // Settled for good: the paused timeline's last time could sit in a blank moment of the
        // reveal (Reduce Motion stops at 0.4 s, in the cursor's off gap), and turning Reduce
        // Motion off would then redraw it there with nothing to move it on.
        intro.settle()
    }

    // MARK: Sign-in

    private func choose(_ method: SignInMethod) {
        guard busy == nil else { return }
        failure = nil
        guard method != .email else {
            showsEmail = true
            return
        }
        busy = method
        Task {
            defer { busy = nil }
            do throws(UserFacingError) {
                // False is the person's own cancel: silent.
                _ = try await session.signIn(with: method)
            } catch {
                failure = error.line
                Haptics.error()
            }
        }
    }

    /// A failed sign-in: one line in the empty band above the first row, overlaid so nothing
    /// moves. Two lines grow upward.
    private var errorLine: some View {
        ZStack(alignment: .bottom) {
            if let failure {
                Text(failure)
                    .font(Typeface.meta)
                    .foregroundStyle(Palette.dangerText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .transition(.opacity.combined(with: .offset(y: Spacing.tight)))
                    .accessibilityIdentifier("welcome.error")
            }
        }
        .alignmentGuide(.top) { $0[.bottom] + Spacing.m }
        .animation(Motion.snap.animation.unlessReduceMotion, value: failure)
    }

    // MARK: Legal

    private var legal: some View {
        Text(Self.legalText)
            .font(Typeface.meta)
            .foregroundStyle(Palette.legal)
            .tint(Palette.label.color)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: WelcomeSizing.legalWidth)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Spacing.xl)
            // The links open in the browser, whatever the host does with other links.
            .environment(\.openURL, OpenURLAction { _ in .systemAction })
    }

    /// The legal line, its links underlined.
    private static let legalText: AttributedString = {
        let markdown = "By continuing, you agree to the [Terms](https://cmux.com/terms-of-service) and [Privacy Policy](https://cmux.com/privacy-policy)."
        var text = (try? AttributedString(markdown: markdown)) ?? AttributedString(markdown)
        for run in text.runs where run.link != nil {
            text[run.range].underlineStyle = .single
        }
        return text
    }()
}
