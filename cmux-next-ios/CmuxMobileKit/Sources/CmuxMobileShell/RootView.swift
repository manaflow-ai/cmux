#if os(iOS)
import CmuxMobileBilling
import CmuxMobileAgentChat
import CmuxMobileAuth
import CmuxMobileArtifacts
import CmuxMobileBrowserStream
import CmuxMobileChief
import CmuxConnectivityTelemetry
import CmuxMobileDesign
import CmuxMobileFeed
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileNotifications
import CmuxMobileTransport
import CmuxMobileOnboarding
import CmuxMobileScreenSharing
import CmuxMobileSentry
import CmuxMobileSettings
import CmuxMobileVoice
import CmuxMobileWorkspaces
import CmuxMobileSupport
import CmuxMobileTerminal
import SwiftUI
import OSLog
import UIKit

private let log = Logger(subsystem: "dev.cmux.mobile", category: "shell")
private let theme = CmuxMobileTheme.standard

/// The app's root: launch handoff, then Welcome (signed out), first-run setup,
/// or the shell (signed in).
public struct RootView: View {
    @State private var auth: CmuxMobileAuthModel
    @State private var store: AppStore
    @State private var settings = SettingsStore()
    @State private var sidebar = SidebarModel()
    /// The app's keyboard notifications, for every keyboard-pinned composer.
    @State private var keyboard = MobileKeyboardFrameTracker()
    /// The window's layout class: a fold or unfold changes it, and the orientations follow.
    @Environment(\.cmuxMobileLayoutClass) private var layoutClass
    @State private var launchFinished = false
    @State private var previewSweepStarted = false
    /// Live data from sign-in on (setup included); nil in mock mode.
    @State private var live: LiveCoordinator?
    /// Setup's steps, fixed once the team list has loaded so a Mac appearing
    /// mid-setup does not swap the page under the user.
    @State private var setupPlan: [SetupFlow.Step]?
    /// Whether setup asks for notifications (a push build the system has not
    /// asked yet); nil until known.
    @State private var asksNotifications: Bool?
    /// The review demo account's Cloud Chief is running (started here, since that
    /// account has no live coordinator to start it).
    @State private var reviewDemoChief = false
    /// The launch handed off straight to Welcome: Welcome is cut in (it
    /// redraws the launch mark and plays its intro) instead of crossfading.
    /// Fixed for the session, so a Welcome rebuilt mid-intro keeps playing;
    /// cleared on sign-out, where Welcome crossfades in, settled.
    @State private var welcomeCut = false
    /// Welcome's email sheet is up. Presented here, over every destination, so the code that signs
    /// in slides it down over setup (or Home) instead of taking it away with Welcome in one frame (T48).
    @State private var showsEmail = false
    /// The email sheet sliding down over the next screen, until its dismissal ends (`ScreenHandoff`).
    @State private var sheetLeaving: ScreenHandoff.Motion?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("cmuxMobile.setupComplete") private var setupComplete = false
    /// Setup ended in this session (its last page, or nothing left to ask). The shell follows it
    /// at once, whatever the stored flag reads back: a launch argument (`-cmuxMobile.setupComplete
    /// NO`, `-cmux-mobile-setup-step`) pins the stored flag, and setup could never be left. Cleared
    /// on sign-out.
    @State private var setupFinished = false
    /// The account whose preferences are live (`AccountPreferences`); sign-out
    /// puts them away under it.
    @State private var accountUserID: String?
    /// A Mac's invite for a new machine (`https://cmux.com/pair?i=…`): Pair Another Machine, its code filled in.
    @State private var machineInvite: MachineInvite?
    /// The signed-in shell's one model, kept across this view's updates (`ShellView.init`).
    @State private var shellModel = KeptModel<ShellModel>()
    #if DEBUG
    /// The pair demo's mock approval (`runSetupPairDemo`), over `-cmux-mobile-setup-approval`.
    @State private var mockApproval: String?
    #endif
    /// App Store plans (Settings → Plan), built once for the process so its
    /// `Transaction.updates` listener outlives every screen; nil hides Plan.
    /// Never built while billing is off (``BillingGate``, v1), so StoreKit is never touched.
    @State private var billing: BillingModel?
    /// DEBUG `devswitch.billing.enabled` (``BillingGate``); release builds ignore it.
    @AppStorage(BillingGate.switchKey) private var billingSwitch: String?
    /// Closes the app to a person whose shared age range is under 18 (docs/AGE-RANGE.md).
    @State private var age = AgeRangeSystem.makeGate()
    @Environment(\.scenePhase) private var scenePhase
    #if DEBUG
    /// DEBUG `devswitch.age.signal` (`AgeRangeSystem.picked`).
    @AppStorage(DevSwitch.ageSignal.key) private var ageSwitch: String?
    #endif
    private let options: ShellLaunchOptions

    public init(auth: CmuxMobileAuthModel, store: AppStore, options: ShellLaunchOptions = ShellLaunchOptions()) {
        // Settings → Transport's Tailscale row asks the link core whether this iPhone is on a tailnet.
        TailscaleStatus.probe = { TailscaleOnly.isConnected() }
        _auth = State(initialValue: auth)
        // Live auth: teams, Macs and workspaces come only from Stack and the
        // Mac (the sample data stays only for mock mode).
        if !auth.isMock {
            store.teams = []
            store.activeTeamID = ""
            store.workspaces = []
        }
        _store = State(initialValue: store)
        self.options = options
        #if DEBUG
        // `-cmux-mobile-mac-appearance NAME`: a Mac's appearance frame as a fixture (the chat's look).
        CmuxMobileMacTheme.shared.applyLaunchFixture()
        #endif
    }

    private enum Destination: Hashable { case underage, welcome, setup, shell }

    /// The screen changed (sign-in, sign-out, setup's end), in place and settled (the `.transaction`
    /// on the screens). The motion over it: when the email sheet's code signed in, the sheet slides
    /// down over the next screen, as any sheet leaves; otherwise the screen being left, as the window
    /// still shows it, fades out over the next one with the `gentle` spring (`LeavingScreenFade`).
    /// Reduce Motion: a quicker crossfade (`snap`) every time, the sheet hidden at once under it.
    /// Work that waits for the change (Home's warm-ups, `ScreenHandoff.whenStill`) runs once the fade
    /// and the sheet's dismissal have ended.
    private func handOff() {
        #if DEBUG
        HandoffMeter.screenChanging()
        #endif
        guard launchFinished else { return }
        let underSheet = showsEmail
        if !underSheet || reduceMotion {
            LeavingScreenFade.run(reduceMotion ? theme.motion.snap : theme.motion.gentle, hidingSheet: underSheet)
        }
        guard underSheet else { return }
        sheetLeaving?.finished()
        sheetLeaving = ScreenHandoff.started()
        var dismissal = Transaction()
        dismissal.disablesAnimations = reduceMotion
        withTransaction(dismissal) { showsEmail = false }
    }

    private var destination: Destination {
        if age.isBlocked { return .underage }
        guard auth.isSignedIn else { return .welcome }
        if setupFinished { return .shell }
        return accountSetupComplete && !options.forceSetup ? .shell : .setup
    }

    /// Setup done for the signed-in account. Right after sign-in, before its
    /// preferences are live, it reads the account's record, so the same
    /// account signing in again never sees setup flash in.
    private var accountSetupComplete: Bool {
        guard !auth.isMock, let id = auth.user?.id, accountUserID != id else { return setupComplete }
        return AccountPreferences.standard.value("cmuxMobile.setupComplete", userID: id) as? Bool ?? false
    }

    public var body: some View {
        ZStack {
            theme.colors.bg.color.ignoresSafeArea()
            #if DEBUG
            // `-cmux-scroll-edge-probe`: the scroll edge effects on screen, for UI tests.
            if #available(iOS 26, *), ScrollEdgeProbe.enabled { ScrollEdgeProbeAnchor().frame(width: 1, height: 1).accessibilityHidden(true) }
            #endif
            if launchFinished {
                Group {
                    switch destination {
                    case .underage:
                        UnderageView(isChecking: age.isChecking, stillBlocked: age.stillBlocked) { Task { await age.checkAgain() } }
                    case .welcome:
                        WelcomeView(auth: auth, showsEmail: $showsEmail, playsLaunchIntro: welcomeCut, initialEmail: options.initialEmail)
                    case .setup:
                        SetupFlow(
                            steps: setupSteps, auth: auth, store: store,
                            signOut: { Task { await auth.signOut() } },
                            teamPicked: { _ in live?.activeTeamChanged() },
                            personalPicked: { live?.selectPersonal() },
                            teamCreated: teamCreated,
                            initialStep: setupInitialStep,
                            approvals: { setupApprovals() },
                            askMacs: { askSetupMacs() },
                            askAgain: { live?.retry(macID: $0) },
                            useAllowedMac: { live?.focusAllowedMac() },
                            planPage: setupPlanPage
                        ) {
                            setupComplete = true
                            setupFinished = true
                            theme.haptics.success()
                        }
                    case .shell:
                        ShellView(store: store, auth: auth, settings: settings, sidebar: sidebar, live: live, options: options, kept: shellModel)
                            // The demo flag changing rebuilds the shell for the new content.
                            .id(auth.isReviewDemo)
                    }
                }
                // At launch, Welcome replaces the launch mark in a cut (`welcomeCut`: a transaction
                // that disables animations) and a restored session's screen fades in (the launch's
                // `withAnimation`). A later change of screen is in place (the `.transaction` below):
                // `handOff()` moves over it.
                .transition(.opacity)
            } else {
                // Welcome redraws this mark on its first frame and animates it
                // from there, so on that path the swap is a true cut: an
                // animated removal would leave a second, fading chevron behind
                // the welcome (an animation attached to a transition runs even
                // in a `disablesAnimations` transaction).
                LaunchMarkView()
                    .ignoresSafeArea()
                    .transition(destination == .welcome
                        ? .identity
                        : .opacity.combined(with: .scale(scale: 0.92)).animation(theme.motion.snap.animation.unlessReduceMotion))
            }
        }
        // Sign-in, sign-out and setup's end swap the screens in place, with no animation: the screen
        // that arrives is drawn settled at once, under the motion of `handOff()`. Animating the swap
        // itself (the crossfade this had) left nothing to see: the email sheet went with Welcome in
        // one frame, and setup's and the shell's UIKit content arrives and leaves in one frame,
        // so the old screen was gone and the new one faded in from the bare background (T48).
        .transaction(value: destination) { $0.disablesAnimations = true }
        .onChange(of: destination) { handOff() }
        // The app is in front, drawn and unlocked: iOS can show its age range sheet. Its own Task, since that sheet
        // makes the scene inactive, which would cancel a `.task(id:)` before the person answers.
        .onChange(of: canAskAge, initial: true) { _, can in
            if can { Task { await age.check() } }
        }
        // Closed for age: the account leaves this device, so no push, link, shortcut or live data outlives the screen.
        .onChange(of: age.isBlocked && auth.isResolved && auth.isSignedIn, initial: true) { _, leaves in
            guard leaves else { return }
            machineInvite = nil
            Task { await auth.signOut() }
        }
        #if DEBUG
        .onChange(of: ageSwitch) { _, _ in
            Task { await age.restart(system: AgeRangeSystem.picked(), store: AgeRangeSystem.pickedStore()) }
        }
        #endif
        .environment(\.mobileKeyboardFrameTracker, keyboard)
        // A fold or unfold changes the window's size classes with no rotation: the app's
        // orientations follow its layout class.
        .onChange(of: layoutClass) { _, _ in ScreenSharingOrientation.shared.layoutChanged() }
        .environment(offeredBilling)
        // Plans follow the account: a purchase StoreKit still holds is delivered
        // for whoever signs in; sign-out forgets the old account's plan.
        .onChange(of: auth.isResolved ? auth.isSignedIn : nil, initial: true) { _, signedIn in
            syncBilling(signedIn: signedIn)
        }
        // DEBUG: the billing switch applies live (Settings > Developer > Switches, `cmux-dev://switch`).
        .onChange(of: billingOn) { _, _ in
            syncBilling(signedIn: auth.isResolved ? auth.isSignedIn : nil)
        }
        // Settings → Require Face ID (audit B11).
        .cmuxMobileAppLock(enabled: settings.requireFaceID)
        .task {
            guard !previewSweepStarted else { return }
            previewSweepStarted = true
            // A one-shot launch cleanup; active downloads/viewers are protected by
            // the store's ownership registry even when startup races a preview.
            await Task.detached(priority: .utility) {
                ManagedPreviewFile.removeStaleCopies()
            }.value
        }
        .task(id: auth.isResolved) {
            guard auth.isResolved, !launchFinished else { return }
            if !auth.isSignedIn, !auth.isMock { AccountSignOut().settleLaunchSignedOut() }
            syncTeams()
            if destination == .welcome {
                // Welcome draws the launch mark itself on its first frame and
                // animates it from there, so the swap must not fade either side.
                var cut = Transaction()
                cut.disablesAnimations = true
                withTransaction(cut) {
                    welcomeCut = true
                    launchFinished = true
                }
            } else {
                withAnimation(theme.motion.gentle.animation.unlessReduceMotion) { launchFinished = true }
            }
            #if DEBUG
            // Test-only (compiled out of Release): a launch is handed a URL as the system opens one
            // (.onOpenURL below). `simctl openurl` of an https link cmux.com's site association does
            // not claim lands in Safari, so UI tests and fleet simulator runs open `/pair?i=` here.
            if let text = ProcessInfo.processInfo.environment["CMUX_MOBILE_OPEN_URL"], let url = URL(string: text),
               let opened = OpenedURL(url: url) {
                open(opened)
            }
            if options.setupPairDemo { await runSetupPairDemo() }
            if options.setupNoMac, let index = store.teams.firstIndex(where: { $0.id == store.activeTeamID }) {
                store.teams[index].macs = []
            }
            if options.setupNeverPaired { store.accountMacCount = 0 }
            // Several approval states: as many of the space's Macs come online, for captures of the list.
            let approvalStates = options.setupApproval?.split(separator: ",").count ?? 0
            if auth.isMock, approvalStates > 1, let index = store.teams.firstIndex(where: { $0.id == store.activeTeamID }) {
                for mac in store.teams[index].macs.indices.prefix(approvalStates) { store.teams[index].macs[mac].isOnline = true }
            }
            if options.welcomeError, !auth.isSignedIn {
                auth.errorMessage = CmuxMobileAuthModel.message(for: URLError(.notConnectedToInternet), provider: .google)
            }
            // The hand-off's --no-auth proof (DogfoodReadiness): this launch resolved signed out.
            if !auth.isSignedIn, !auth.isMock { DogfoodReadiness(auth: auth).writeSignedOut(apiBase: auth.apiBaseURL) }
            // A second link opened by the app itself a while after launch (pair-e2e's start-on-send:
            // the first message once the tab's chat is open). `simctl openurl` of a custom scheme on a
            // running app stops at the system's "Open in cmux?" alert, which no driver here can answer.
            let env = ProcessInfo.processInfo.environment
            if let text = env["CMUX_MOBILE_THEN_OPEN_URL"], let url = URL(string: text), let then = OpenedURL(url: url) {
                try? await Task.sleep(for: .seconds(Double(env["CMUX_MOBILE_THEN_AFTER_S"] ?? "") ?? 20))
                if !Task.isCancelled { open(then) }
            }
            #endif
        }
        // Signed in (or out): live data and the team list follow the account.
        // The review demo flag is part of the key: a cached identity from before the
        // flag, refreshed with it, switches between live data and the demo space.
        .task(id: auth.isResolved ? auth.user.map { "\($0.id)|\(auth.isReviewDemo)" } : nil) {
            // A reply a cold background launch is sending holds the device's one
            // signaling socket: let it finish before this coordinator dials.
            await PushReplies.shared.headlessFinished()
            accountChanged()
            await auth.loadTeams()
        }
        // The account's own preferences (setup done, its Mac per team, last
        // tab) come back before the first frame of its session, so the same
        // account signing in again skips setup (verify/persistence.md).
        .onChange(of: auth.isResolved ? (auth.isSignedIn ? auth.user?.id : "") : nil, initial: true) { _, id in
            guard auth.isResolved, !auth.isMock else { return }
            // A restored session publishes the active push account too. A
            // signed-out launch removes the old marker while retaining keys.
            PushActiveAccountMirror.shared.update(userID: id?.isEmpty == true ? nil : id)
            guard let id, !id.isEmpty else { return }
            AccountPreferences.standard.activate(userID: id)
            store.reloadTabMemory() // the account's own last tabs, now that the launch knows whose they are
            accountUserID = id
        }
        // Connectivity telemetry follows the account: the cmux team's own accounts
        // (@manaflow.ai, @cmux.com) record verbosely, everyone else sampled and text-free.
        .onChange(of: auth.isResolved && auth.isSignedIn && !auth.isMock ? auth.user?.email : nil, initial: true) { _, email in
            ConnectivityTelemetry.shared.startOnPhone()
            PhoneSurfaceLatency.start()
            ConnectivityTelemetry.shared.setAccount(email: email)
            PhoneTelemetryUplinkStart.run(auth: auth)
            // Sentry follows the audience too: the team's accounts always report, an App Store build's
            // others only when they share diagnostics (IOSSentryPolicy). Starts or stops it now.
            IOSSentry.shared.evaluate()
        }
        // The uplink also follows signed in or out itself (an account may have no email).
        .onChange(of: auth.isResolved && auth.isSignedIn && !auth.isMock, initial: true) { _, _ in
            PhoneTelemetryUplinkStart.run(auth: auth)
        }
        .onChange(of: auth.teamList) { _, _ in syncTeams() }
        // A Mac's invite for a new machine (`https://cmux.com/pair?i=…`) opens Pair Another Machine.
        // Any other cmux link (`cmux://tab/…`, Safari, Messages, Notes) opens what it names.
        // DEBUG and Demo builds: `cmux-dev://switch?…` sets a developer switch in place (no navigation).
        .onOpenURL { url in
            if let opened = OpenedURL(url: url) { open(opened) }
        }
        // A universal link (`https://cmux.com/link/…`, `/deeplink/agent`, `/pair?i=`, a cloud group's page).
        .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
            guard let url = activity.webpageURL, let opened = OpenedURL(url: url) else { return }
            open(opened)
        }
        // Welcome's email sheet, over every screen, so it outlives Welcome: when its code signs in,
        // `handOff()` slides it down over the next screen (T48).
        .emailSignInSheet(isPresented: $showsEmail, auth: auth, initialEmail: options.initialEmail) {
            sheetLeaving?.finished()
            sheetLeaving = nil
        }
        .sheet(item: $machineInvite) { invite in
            NavigationStack {
                MachineInviteSheet(invite: invite) { machineInvite = nil }
            }
        }
        // Over every page: the terminals give their sizes back to their Macs (ShellModel).
        .onChange(of: machineInvite != nil) { _, shown in shellModel.current?.machineInviteShown = shown }
        .onChange(of: auth.teamList.phase, initial: true) { _, _ in planSetup() }
        .onChange(of: asksNotifications) { _, _ in planSetup() }
        .task(id: auth.isSignedIn) {
            guard auth.isSignedIn else { return }
            asksNotifications = await SetupFlow.asksForNotifications()
        }
        .onChange(of: auth.isSignedIn) { _, signedIn in
            if signedIn { theme.haptics.success() } else { signedOut() }
        }
        .onChange(of: settings.appearance, initial: true) { _, mode in
            applyAppearance(mode)
        }
    }

    private var canAskAge: Bool { launchFinished && scenePhase == .active && !NotificationRouter.shared.appLocked }

    private func open(_ opened: OpenedURL) {
        // Closed for age: only a developer switch (DEBUG) still applies.
        if age.isBlocked, !opened.isDevSwitch { return }
        switch opened {
        case .machineInvite(let invite):
            log.info("opening a Mac's invite for a new machine")
            machineInvite = invite
        case .link(let link):
            NotificationRouter.shared.open(link: link)
        case .devSwitch(let command):
            // Only the stored value changes; views reading `devswitch.<name>` redraw in place.
            #if DEBUG
            let outcome = DevSwitches.apply(command)
            log.notice("dev switch: \(String(describing: outcome), privacy: .public)")
            #else
            _ = command
            #endif
        case .devChatSend(let text):
            // The open chat types it and sends it through its own composer (AgentChatScreen `run`).
            #if DEBUG
            log.notice("dev chat send: \(text.count, privacy: .public) characters")
            DemoDirector.shared.post(.chatSend(text))
            #else
            _ = text
            #endif
        case .devPerf(let host, let query):
            #if DEBUG
            log.notice("dev perf link: \(host, privacy: .public)")
            PerfTools.shared.open(host: host, query: query)
            #else
            _ = (host, query)
            #endif
        case .share(let job):
            // The Share extension opened the app on a share: it is sent from the inbox at once.
            log.info("opened on share \(job, privacy: .public)")
            ShareDeliveries.shared.drain()
        case .devSharePreview(let host, let query):
            #if DEBUG
            SharePreview.shared.open(host: host, query: query)
            #else
            _ = (host, query)
            #endif
        }
    }

    /// Whether billing is on now (``BillingGate``): always ``BillingGate/billingEnabled`` in a
    /// release build, the developer switch in a DEBUG one.
    private var billingOn: Bool { BillingGate.isEnabled(stored: billingSwitch) }

    /// The billing model every surface reads (Settings → Plan, setup's plans page, the DEBUG
    /// plans rig); nil while billing is off, so none of them draws.
    private var offeredBilling: BillingModel? { BillingGate.offered(billing, enabled: billingOn) }

    /// Builds the billing model on the first sign-in with billing on (start() also retries held
    /// transactions), delivers held purchases for a new account, and forgets the plan on sign-out.
    /// With billing off it builds nothing and calls no StoreKit API.
    private func syncBilling(signedIn: Bool?) {
        guard let signedIn else { return }
        guard signedIn else { billing?.resetForSignOut(); return }
        guard billingOn else { return }
        if let billing {
            // Another account signed in: deliver what StoreKit still holds for it now.
            Task { await billing.retryUndeliveredTransactions() }
            return
        }
        billing = auth.makeBillingModel(bundleIdentifier: Bundle.main.bundleIdentifier, billingEnabled: true)
        #if DEBUG
        // Screenshot rig (BillingDemo): the real plans screen over an in-memory server.
        if let demo = BillingDemo() { billing = demo.makeModel(bundleIdentifier: Bundle.main.bundleIdentifier ?? "dev.cmux.mobile") }
        #endif
        billing?.start()
    }

    private var setupSteps: [SetupFlow.Step] {
        if options.setupPairDemo { return [.pairMac, .notifications] }
        #if DEBUG
        // Captures of one page: every page, in setup's order, so Back walks them all.
        // The plans page only with a billing model (BillingDemo in captures), as in a real plan.
        if let step = options.setupStep {
            return SetupFlow.captureSteps(sellsPlans: offeredBilling != nil,
                                          permissions: PermissionsOnboardingVariant.current() != nil || step == SetupFlow.Step.permissions.rawValue,
                                          diagnostics: offersDiagnostics || step == SetupFlow.Step.diagnostics.rawValue)
        }
        #endif
        // Until the team list loads, the team step shows its loading state
        // (and a failed list still lets the user choose Personal). The intro
        // is the root from the first frame, so the plan never swaps it.
        return setupPlan ?? SetupFlow.plan(teamCount: 0, macReady: false, asksNotifications: asksNotifications == true,
                                           permissions: PermissionsOnboardingVariant.current(), offersDiagnostics: offersDiagnostics)
    }

    /// Setup's optional Share diagnostics page: every build and account, cmux team included, while no choice is stored
    /// (``DiagnosticsSharingMode/offersOnboardingChoice(defaults:environment:)``).
    private var offersDiagnostics: Bool {
        DiagnosticsSharingMode.offersOnboardingChoice()
    }

    /// Setup's plans page over this account's billing model; none (and no page) without one
    /// (mock sign-in, a build with no billing service, billing off).
    private var setupPlanPage: SetupFlow.PlanPage? {
        guard let billing = offeredBilling else { return nil }
        return SetupFlow.PlanPage(skips: { billing.account.setupSkipsPlans }) { next in
            AnyView(OnboardingPlansPage(next: next).environment(billing))
        }
    }

    /// DEBUG: the page `-cmux-mobile-setup-step` opens on.
    private var setupInitialStep: SetupFlow.Step? {
        #if DEBUG
        return options.setupStep.flatMap(SetupFlow.Step.init(rawValue:))
        #else
        return nil
        #endif
    }

    /// The active space's online Macs and where each stands on this iPhone, for Connect your
    /// Mac: live, each Mac's answer on its own link (`LiveCoordinator.macAccess`); mock, allowed,
    /// unless a DEBUG launch argument or the pair demo says otherwise.
    private func setupApprovals() -> [MacApproval] {
        if let live {
            return live.ownOnlineMacs.map { mac in
                let state: MacApproval.State = switch live.macAccess[mac.id] {
                case .allowed?: .allowed
                case .asking?: .asking
                case .refused?: .refused
                case .failed(let reason, let canRetry)?: .failed(reason, canRetry: canRetry)
                // No answer yet: connecting, unless a dial failed or the session ended.
                case nil: switch live.linkTrouble(macID: mac.id) {
                    case .unreachable?: .unreachable
                    case .signedOut?: .signedOut
                    case nil: .connecting
                    }
                }
                return MacApproval(id: mac.id, name: mac.name, state: state)
            }
        }
        let macs = store.activeTeam?.listedMacs.filter(\.isOnline) ?? []
        #if DEBUG
        // `demo` starts connecting from the first frame, so setup plans Connect your Mac whenever
        // the team list arrives (its flip runs once the page shows, `askSetupMacs`).
        let spec = mockApproval ?? (options.setupApproval == "demo" ? "connecting" : options.setupApproval)
        let states = spec?.split(separator: ",").compactMap(Self.mockApprovalState) ?? []
        #else
        let states: [MacApproval.State] = []
        #endif
        return macs.enumerated().map { index, mac in
            MacApproval(id: mac.id, name: mac.name, state: states.isEmpty ? .allowed : states[min(index, states.count - 1)])
        }
    }

    /// Connect your Mac is on screen: every online Mac of the space dials, so each one asks
    /// about this iPhone (only the focused Mac dials during setup otherwise).
    private func askSetupMacs() {
        if let live {
            live.showing(macIDs: nil)
            return
        }
        #if DEBUG
        guard options.setupApproval == "demo", mockApproval == nil else { return }
        mockApproval = "connecting"
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            mockApproval = "asking"
            try? await Task.sleep(for: .seconds(3.5))
            mockApproval = "allowed"
        }
        #endif
    }

    #if DEBUG
    private static func mockApprovalState(_ name: Substring) -> MacApproval.State? {
        switch name {
        case "connecting": .connecting
        case "asking": .asking
        case "refused": .refused
        case "unreachable": .unreachable
        case "failed": .failed(LinkPairing.identityChanged, canRetry: false)
        // retry-prompt-ok: re-asks the Mac's Allow prompt (a side effect on the Mac)
        case "failed-retry": .failed(String(localized: "Nobody answered on the Mac in time. Try again, then click Allow there."), canRetry: true)
        case "signed-out": .signedOut
        case "allowed": .allowed
        default: nil
        }
    }
    #endif

    /// Fixes setup's steps once the account's teams are known.
    private func planSetup() {
        // The review demo's space is local: setup never waits on the Stack team list for it. Its
        // demo Mac has no live link, so it counts as allowed (`setupApprovals`). Connect your Mac
        // is still planned for it, already showing "MacBook Pro is ready" with Continue
        // (`SetupFlow`), as the review notes tell the reviewer (Aziz 2026-12-06). Presentation
        // only: nothing dials, pairs or asks a Mac for that account.
        guard auth.teamList.isLoaded || auth.isReviewDemo, setupPlan == nil, let asksNotifications else { return }
        let count = auth.isMock || auth.isReviewDemo ? store.teams.count : auth.teamList.teams.count
        let steps = SetupFlow.plan(teamCount: count,
                                   macReady: !auth.isReviewDemo && MacApproval.anyAllowed(setupApprovals()),
                                   asksNotifications: asksNotifications,
                                   sellsPlans: offeredBilling != nil,
                                   permissions: PermissionsOnboardingVariant.current(),
                                   offersDiagnostics: offersDiagnostics)
        setupPlan = steps
        log.info("setup plan: \(String(describing: steps), privacy: .public)")
        // Nothing to set up (one team, a Mac online, notifications decided).
        if steps.isEmpty, destination == .setup {
            setupComplete = true
            if !options.forceSetup { setupFinished = true }
        }
    }

    private func syncTeams() {
        let teams = auth.teams
        log.info("Stack teams: \(teams.count, privacy: .public)")
        // The review demo account keeps its demo space (accountChanged).
        guard !auth.isReviewDemo else { return }
        if let live {
            // Live: Macs come from the cmux-next-ios service, never the samples. An
            // account with no team uses its personal space, once that is known.
            guard auth.teamList.isLoaded else { return }
            live.applyAccountTeams(teams, selectedID: auth.selectedTeamID)
            return
        }
        guard !teams.isEmpty else { return }
        if auth.isMock {
            store.applyAccountTeams(teams, selectedID: auth.selectedTeamID)
        } else {
            store.applyLiveTeams(teams, selectedID: auth.selectedTeamID)
        }
    }

    private func teamCreated(_ team: AppStore.AccountTeam) {
        guard let live else {
            store.applyAccountTeams([team], selectedID: team.id)
            return
        }
        var teams = auth.teams
        if !teams.contains(where: { $0.id == team.id }) { teams.append(team) }
        live.applyAccountTeams(teams, selectedID: team.id)
    }

    /// Every sign-out path (setup's footer, Settings → Sign out, a session the
    /// service ended) lands here: live data stops; the account's teams, Macs,
    /// workspaces, Feed and snapshots leave the screen and the disk; its
    /// preferences are put away under its id; and Welcome crossfades in,
    /// already settled (its intro plays once per cold launch).
    ///
    /// This iPhone keeps its identity for the account: device ids, Secure
    /// Enclave keys and pinned Macs, so its Macs' approvals still hold when the
    /// same account signs in again (verify/persistence.md). Removing it from
    /// the Macs is its own action (Settings → Devices).
    private func signedOut() {
        // Unexpected session loss (without the manual sign-out hook) also
        // makes queued notifications inert on this device.
        if !auth.isMock { PushActiveAccountMirror.shared.update(userID: nil) }
        // A live Chief call (even minimized) ends with the account; a call asked for while signed out is dropped.
        ChiefLiveCall.shared.signedOut()
        ChiefCallLauncher.shared.cancelPending()
        AgentChatLauncher.shared.cancelPending()
        AgentSessionDirectory.shared.newChatDraft = nil
        // Mention in Chief… needs a signed-in shell's Chief.
        ChiefMessenger.shared.compose = nil
        // A pending approval/reply or notification route belongs to the old
        // account, including if sign-out came from an expired server session.
        PushReplies.shared.signedOut()
        // No share of this account waits or is sent later; the sheet asks to sign in.
        ShareDeliveries.shared.signedOut()
        let ending = live
        live = nil
        if reviewDemoChief {
            ChiefSources.shared.stop()
            reviewDemoChief = false
        }
        shellModel.discard { $0.cloudChats = nil }
        setupPlan = nil
        setupFinished = false
        asksNotifications = nil
        if auth.isMock {
            // The next account starts on Home, not in this one's workspace.
            LastOpenMemory.standard.save(nil)
            setupComplete = false
        } else {
            AccountSignOut().signedOut(userID: accountUserID, session: ending)
            accountUserID = nil
        }
        store.resetForSignOut()
        // Every Mac's sign-ins on this iPhone (their pages' web data) and every Mac's choice go.
        // task-owner: one removal per sign-out; nothing waits on it
        Task { await MacSignIns.shared.forgetAll() }
        // Folders on Macs: the next account asks again for each Mac.
        MacFolderAccess.shared.forgetAll()
        // The chats loaded in this launch go too: the next background would save them again.
        AgentSessionDirectory.shared.removeAll()
        // A shared thumbnail cache can still hold this account's file
        // excerpts or images. Clear it, including in-flight reads, before a
        // different account can open an artifact grid in the same process.
        ArtifactThumbnailCacheLifecycle.clearForSignOut()
        // No account's chat text stays for notification previews, and no reply or photo waits (review L4).
        PushRetryStore.app?.removeAll()
        // The App Group is resolved and emptied off the main thread, after any snapshot save in flight.
        let snapshotsCleared = PushSnapshots.clearForSignOut()
        PushReplies.shared.clearOutboxForSignOut(after: snapshotsCleared)
        welcomeCut = false
        log.info("signed out: account state reset, device identity kept")
    }

    /// Starts live data for a signed-in account (before setup, so setup sees
    /// real Macs) and stops it on sign-out.
    private func accountChanged() {
        guard let user = auth.user, auth.isSignedIn else {
            live?.stop()
            live = nil
            setupPlan = nil
            return
        }
        // The App Review demo account: its demo Mac and workspaces, and no live
        // data (nothing dials a Mac, nothing registers this phone for pushes).
        if auth.isReviewDemo {
            live?.stop()
            live = nil
            // An earlier live account's sign-out hook (pushes, Screen Sharing) is not this one's.
            auth.willSignOut = nil
            if store.teams.first?.id != AppStore.reviewDemoTeamID { store.loadReviewDemo() }
            // Its Cloud Chief, as LiveCoordinator starts it for every other account.
            if !reviewDemoChief {
                ChiefSources.shared.start(userID: user.id, config: .current(buildSpace: auth.buildSpace)) { [auth] force in
                    try await auth.serviceAccessToken(forceRefresh: force)
                }
                reviewDemoChief = true
            }
            // The demo Mac's Chief answers in the phone, as its terminals do (no Cloud, no Mac, no AI).
            ChiefSources.shared.useReviewDemo(macName: store.teams.first?.macs.first?.name ?? "MacBook Pro")
            planSetup()
            return
        }
        if reviewDemoChief {
            // The flag was removed: live data replaces the demo space.
            ChiefSources.shared.stop()
            reviewDemoChief = false
        }
        if store.teams.first?.id == AppStore.reviewDemoTeamID {
            store.teams = []
            store.activeTeamID = ""
            store.workspaces = []
        }
        #if DEBUG
        if auth.isMock, store.teams.isEmpty {
            // Mock mode signed in again after a sign-out: the sample data comes back.
            let sample = AppStore.mock()
            store.teams = sample.teams
            store.activeTeamID = sample.activeTeamID
            store.workspaces = sample.workspaces
        }
        #endif
        guard live == nil, !auth.isMock, let base = auth.apiBaseURL else { return }
        let coordinator = LiveCoordinator.forAccount(auth: auth, user: user, base: base, store: store, transport: settings.transport)
        coordinator.onFollow = { [auth] teamID in
            guard !teamID.hasPrefix("personal-") else { return }
            Task { await auth.selectTeam(teamID) }
        }
        live = coordinator
        // The incident watch follows the app in front from UIKit, starting with its state now.
        coordinator.followApplicationState()
        PushReplies.shared.attach(live: coordinator)
        // Before the session ends: stop pushes to this phone. The Macs keep
        // their approval of it (verify/persistence.md).
        auth.willSignOut = AccountSignOut().willSignOut { [weak coordinator] in
            // Disarm queued replies before the sign-out network work suspends.
            PushReplies.shared.signedOut()
            // Open connectivity incidents end now, sent while the token still works.
            await coordinator?.endIncidentsBeforeSignOut()
            // Withhold content before network sign-out can leave this device.
            // The marker lives independently of the pairing keys we retain.
            await PushActiveAccountMirror.shared.clearBeforeSignOut()
            await PushRegistration.shared.unregister()
            // Screen Sharing: end the session on screen and sign this phone out of the device hub
            // while the account can still reach it (docs/device-hub/PROTOCOL.md, sign-out).
            await ScreenSharingService.current?.signOutBeforeSessionEnds()
        }
        log.info("live data on \(base.host() ?? "", privacy: .public)")
        syncTeams()
        #if DEBUG
        // Test-only (compiled out of Release): the hand-off (scripts/review.sh) names the tagged Mac
        // to focus; a device id, no secret. Pairing is still the Mac's decision.
        if let mac = ProcessInfo.processInfo.environment["CMUX_MOBILE_FOCUS_MAC"], !mac.isEmpty {
            coordinator.dogfoodFocusMacID = mac
        }
        // The end-of-task hand-off's signed-in (and paired) proof, when its launcher asks.
        DogfoodReadiness(auth: auth).start(auth: auth, live: coordinator, apiBase: base)
        #endif
    }

    #if DEBUG
    /// `-cmux-mobile-setup-pair`: the active team's Macs vanish, then a Mac comes
    /// online 4 s in (recording pace, not synchronization). With
    /// `-cmux-mobile-setup-pair-elsewhere` it comes online in another team, and the
    /// phone follows it there as live discovery does. With
    /// `-cmux-mobile-setup-pair-other-account` no Mac uses the account at all.
    private func runSetupPairDemo() async {
        guard let index = store.teams.firstIndex(where: { $0.id == store.activeTeamID }) else { return }
        let macs = store.teams[index].macs
        if ProcessInfo.processInfo.arguments.contains("-cmux-mobile-setup-pair-other-account") {
            // No Mac uses this account anywhere: the setup step says so.
            for i in store.teams.indices { store.teams[i].macs = [] }
            store.accountMacCount = 0
            return
        }
        let elsewhere = ProcessInfo.processInfo.arguments.contains("-cmux-mobile-setup-pair-elsewhere")
        if elsewhere {
            for i in store.teams.indices { store.teams[i].macs = [] }
        } else {
            store.teams[index].macs = []
        }
        try? await Task.sleep(for: .seconds(4))
        guard elsewhere else {
            // The Mac appears and asks about this iPhone; its person allows it a few seconds later.
            mockApproval = "asking"
            store.teams[index].macs = macs
            try? await Task.sleep(for: .seconds(3.5))
            mockApproval = "allowed"
            return
        }
        guard let other = store.teams.first(where: { $0.id != store.activeTeamID }) else { return }
        let mac = macs.first(where: \.isOnline) ?? MacDevice(id: "mac-elsewhere", name: "Aziz's MacBook Pro", isOnline: true)
        let found = [DiscoveredMac(id: mac.id, name: mac.name, isOnline: true, teamID: other.id)]
        store.mergeDiscoveredMacs(found)
        if let team = store.teamToFollow(found, previouslyOnline: nil) {
            log.info("setup demo: following the Mac to \(team.name, privacy: .public)")
            store.selectTeam(team.id)
        }
    }
    #endif

    private func applyAppearance(_ mode: AppearanceMode) {
        let style: UIUserInterfaceStyle = switch mode {
        case .light: .light
        case .dark: .dark
        case .system: .unspecified
        }
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows { window.overrideUserInterfaceStyle = style }
        }
    }
}
#endif
