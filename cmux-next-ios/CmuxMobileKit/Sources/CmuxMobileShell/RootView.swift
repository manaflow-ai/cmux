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

/// Launch options read from the process (DEBUG verification hooks included).
public struct ShellLaunchOptions: Sendable {
    public var initialTab: String?
    public var sidebarOpen = false
    public var demo: String?
    public var forceSetup = false
    public var initialEmail: String?
    /// DEBUG: open setup on the Connect your Mac step, with no Mac until a
    /// few seconds in (the presence flip, for recordings).
    public var setupPairDemo = false
    /// DEBUG: open setup on this page (`SetupFlow.Step` case name), the pages
    /// before it under it (`-cmux-mobile-setup-step notifications`).
    public var setupStep: String?
    /// DEBUG: setup's active space has no Mac online (`-cmux-mobile-setup-no-mac`).
    public var setupNoMac = false
    /// DEBUG: setup's account has never connected a Mac (`-cmux-mobile-setup-never-paired`;
    /// implies `-cmux-mobile-setup-no-mac`).
    public var setupNeverPaired = false
    /// DEBUG: where mock setup's online Macs stand on this iPhone
    /// (`-cmux-mobile-setup-approval STATE[,STATE…]`, one per online Mac: connecting, asking,
    /// refused, allowed; default allowed). `demo`: connecting until Connect your Mac shows, then
    /// the Mac asks and allows the phone a few seconds later (recordings).
    public var setupApproval: String?
    /// DEBUG: Welcome shows a failed sign-in's message (`-cmux-mobile-welcome-error`).
    public var welcomeError = false
    /// DEBUG: open Settings on this page (`SettingsRoute` case name).
    public var settingsPage: String?
    /// A launch with no demo or forced page goes back to the workspace and
    /// tab that were open (design/terminal P10). `-cmux-mobile-no-restore` opts out.
    public var restoresLastLocation = true

    public init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        func value(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        #if DEBUG
        initialTab = value("-cmux-mobile-tab")
        sidebarOpen = arguments.contains("-cmux-mobile-sidebar-open")
        demo = value("-cmux-mobile-demo") ?? DeveloperOptions.launchDemo.flatMap { DemoDriver.names.contains($0) ? $0 : nil }
        forceSetup = arguments.contains("-cmux-mobile-setup")
        initialEmail = value("-cmux-mobile-email")
        setupPairDemo = arguments.contains("-cmux-mobile-setup-pair")
        if setupPairDemo { forceSetup = true }
        setupStep = value("-cmux-mobile-setup-step")
        setupNeverPaired = arguments.contains("-cmux-mobile-setup-never-paired")
        setupNoMac = setupNeverPaired || arguments.contains("-cmux-mobile-setup-no-mac")
        setupApproval = value("-cmux-mobile-setup-approval")
        if setupStep != nil || setupNoMac { forceSetup = true }
        welcomeError = arguments.contains("-cmux-mobile-welcome-error")
        settingsPage = value("-cmux-mobile-settings-page")
        restoresLastLocation = initialTab == nil && settingsPage == nil && demo == nil && !sidebarOpen
            && !arguments.contains("-CmuxMobileDemo") && DeveloperOptions.launchDemo == nil
        #endif
        if arguments.contains("-cmux-mobile-no-restore") { restoresLastLocation = false }
    }
}

/// The app's root: launch handoff, then Welcome (signed out), first-run setup,
/// or the shell (signed in).
public struct RootView: View {
    @State private var auth: CmuxMobileAuthModel
    @State private var store: AppStore
    @State private var settings = SettingsStore()
    @State private var sidebar = SidebarModel()
    /// The app's keyboard notifications, for every keyboard-pinned composer.
    @State private var keyboard = MobileKeyboardFrameTracker()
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
    /// The App Store pause (``ComingSoonGate``): its flag, read from launch on.
    @State private var comingSoon = ComingSoonGate.shared
    /// DEBUG `devswitch.coming-soon`; release builds ignore it.
    @AppStorage(ComingSoonGate.switchKey) private var comingSoonSwitch: String?
    /// DEBUG `devswitch.coming-soon.style`: which Coming Soon look draws (captures).
    @AppStorage(DevSwitches.key("coming-soon.style")) private var comingSoonStyle: String?
    /// Coming Soon's "Sign In" was tapped: Welcome shows over it until sign-in or Back.
    @State private var comingSoonSignIn = false
    @Environment(\.scenePhase) private var scenePhase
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

    private enum Destination: Hashable { case comingSoon, welcome, setup, shell }

    /// Whether Coming Soon covers the app now: the flag (``ComingSoonGate``, decided in Rust), with
    /// the App Review demo account exempt. It covers sign-in too, with its own "Sign In" way through,
    /// so the reviewer (or any account the flag service exempts) still gets in.
    private var comingSoonShows: Bool {
        comingSoon.shows(exempt: auth.isSignedIn && auth.isReviewDemo, devSwitch: comingSoonSwitch)
    }

    private var destination: Destination {
        if comingSoonShows, auth.isSignedIn || !comingSoonSignIn { return .comingSoon }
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
            if launchFinished {
                Group {
                    switch destination {
                    case .comingSoon:
                        ComingSoonView(
                            style: ComingSoonView.Style(rawValue: comingSoonStyle ?? "") ?? .lockup,
                            account: auth.isSignedIn ? (auth.user?.email ?? auth.user?.name) : nil,
                            signIn: { comingSoonSignIn = true },
                            signOut: { Task { await auth.signOut() } }
                        )
                    case .welcome:
                        WelcomeView(auth: auth, playsLaunchIntro: welcomeCut && !comingSoonShows, initialEmail: options.initialEmail)
                            .overlay(alignment: .topLeading) {
                                if comingSoonShows { comingSoonBack }
                            }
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
                // The launch-to-Welcome swap is a cut on both sides (an
                // animation attached to a transition ignores the cut's
                // transaction); every other swap crossfades, Welcome's exit
                // after sign-in included.
                .transition(welcomeCut && destination == .welcome
                    ? .asymmetric(insertion: .identity, removal: .opacity.animation(theme.motion.gentle.animation.unlessReduceMotion))
                    : .opacity.animation(theme.motion.gentle.animation.unlessReduceMotion))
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
        .animation(theme.motion.gentle.animation.unlessReduceMotion, value: destination)
        .environment(\.mobileKeyboardFrameTracker, keyboard)
        // A fold or unfold resizes the window with no rotation: the app's orientations follow it.
        .onGeometryChange(for: Bool.self) { proxy in
            let insets = proxy.safeAreaInsets
            return ScreenSharingOrientation.isUnfolded(windowSize: CGSize(
                width: proxy.size.width + insets.leading + insets.trailing,
                height: proxy.size.height + insets.top + insets.bottom))
        } action: { _ in
            ScreenSharingOrientation.shared.foldChanged()
        }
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
        // A first launch (no stored Coming Soon answer) holds the launch mark until the flag's
        // answer or its 1.5 s deadline, so Coming Soon never flashes in over Welcome.
        .task(id: auth.isResolved && comingSoon.isSettled) {
            guard auth.isResolved, comingSoon.isSettled, !launchFinished else { return }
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
            #endif
        }
        // Signed in (or out): live data and the team list follow the account.
        // The review demo flag is part of the key: a cached identity from before the
        // flag, refreshed with it, switches between live data and the demo space.
        .task(id: auth.isResolved ? auth.user.map { "\($0.id)|\(auth.isReviewDemo)|\(comingSoonShows)" } : nil) {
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
            accountUserID = id
        }
        // Connectivity telemetry follows the account: the cmux team's own accounts
        // (@manaflow.ai, @cmux.com) record verbosely, everyone else sampled and text-free.
        .onChange(of: auth.isResolved && auth.isSignedIn && !auth.isMock ? auth.user?.email : nil, initial: true) { _, email in
            ConnectivityTelemetry.shared.startOnPhone()
            ConnectivityTelemetry.shared.setAccount(email: email)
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
        .sheet(item: $machineInvite) { invite in
            NavigationStack {
                MachineInviteSheet(invite: invite) { machineInvite = nil }
            }
        }
        .onChange(of: auth.teamList.phase, initial: true) { _, _ in planSetup() }
        .onChange(of: asksNotifications) { _, _ in planSetup() }
        .task(id: auth.isSignedIn) {
            guard auth.isSignedIn else { return }
            asksNotifications = await SetupFlow.asksForNotifications()
        }
        .onChange(of: auth.isSignedIn) { _, signedIn in
            comingSoonSignIn = false
            if signedIn { theme.haptics.success() } else { signedOut() }
        }
        // The pause's flag is asked again when the app comes back after a while.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { comingSoon.refreshIfStale() }
        }
        .onChange(of: settings.appearance, initial: true) { _, mode in
            applyAppearance(mode)
        }
    }

    /// Welcome over Coming Soon (its "Sign In"): Back returns to Coming Soon.
    private var comingSoonBack: some View {
        Button {
            comingSoonSignIn = false
        } label: {
            Image(systemName: "chevron.backward")
                .font(.system(size: theme.metrics.glassSymbol, weight: .semibold))
                .foregroundStyle(theme.colors.label)
                .frame(width: theme.metrics.glassButton, height: theme.metrics.glassButton)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .accessibilityLabel(Text("Back"))
        .accessibilityIdentifier("comingSoon.back")
        .padding(.leading, theme.metrics.sideMargin - 4)
        .padding(.top, 4)
    }

    private func open(_ opened: OpenedURL) {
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
        if options.setupStep != nil { return SetupFlow.order.filter { $0 != .createTeam && ($0 != .plan || offeredBilling != nil) } }
        #endif
        // Until the team list loads, the team step shows its loading state
        // (and a failed list still lets the user choose Personal). The intro
        // is the root from the first frame, so the plan never swaps it.
        return setupPlan ?? SetupFlow.plan(teamCount: 0, macReady: false, asksNotifications: asksNotifications == true)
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
        // demo Mac has no live link, so it counts as allowed (`setupApprovals`) and Connect your
        // Mac is planned only when it is offline, as before.
        guard auth.teamList.isLoaded || auth.isReviewDemo, setupPlan == nil, let asksNotifications else { return }
        let count = auth.isMock || auth.isReviewDemo ? store.teams.count : auth.teamList.teams.count
        let steps = SetupFlow.plan(teamCount: count,
                                   macReady: MacApproval.anyAllowed(setupApprovals()),
                                   asksNotifications: asksNotifications,
                                   sellsPlans: offeredBilling != nil)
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
        // Send Message… needs a signed-in shell's Chief.
        ChiefMessenger.shared.compose = nil
        // A pending approval/reply or notification route belongs to the old
        // account, including if sign-out came from an expired server session.
        PushReplies.shared.signedOut()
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
        // Coming Soon covers the app: nothing dials a Mac or loads the account's data until it lifts.
        if comingSoonShows {
            live?.stop()
            live = nil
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

/// One model, built by the first caller and handed to every later one until `discard()`.
@MainActor
final class KeptModel<Model: AnyObject> {
    private var kept: Model?
    private var keptKey: AnyHashable?

    /// The kept model, made once per `key`: a new key (the review demo flag
    /// changing for the same account) makes a new one.
    func model(key: AnyHashable = 0, make: () -> Model) -> Model {
        if let kept, keptKey == key { return kept }
        let made = make()
        kept = made
        keptKey = key
        return made
    }

    func discard(cleanup: (Model) -> Void = { _ in }) {
        if let kept { cleanup(kept) }
        kept = nil
    }
}

/// The signed-in shell: the UIKit drawer container with the team sidebar under
/// a four-tab `TabView`.
struct ShellView: View {
    /// App Store plans from the root (nil hides Settings → Plan).
    @Environment(BillingModel.self) private var billing: BillingModel?
    @State private var shell: ShellModel
    @State private var inviteEmail = ""
    private let options: ShellLaunchOptions
    /// RootView's coordinator; it can arrive after the shell is built.
    private let live: LiveCoordinator?

    /// RootView re-creates this view on every update, and each creation runs this initializer. The
    /// model is built (and wired to `live`, which writes the shared Feed and browser wiring) once, by
    /// the first creation; later ones get the same model, so no throwaway model overwrites that wiring
    /// with closures that die with it.
    init(store: AppStore, auth: CmuxMobileAuthModel, settings: SettingsStore, sidebar: SidebarModel, live: LiveCoordinator?,
         options: ShellLaunchOptions, kept: KeptModel<ShellModel>) {
        let shell = kept.model(key: auth.isReviewDemo) {
            let shell = ShellModel(store: store, auth: auth, settings: settings, sidebar: sidebar)
            shell.attach(live: live)
            #if DEBUG
            // Synthetic connection metadata for captures; never reads a real machine.
            if auth.isMock, UserDefaults.standard.bool(forKey: "cmux-mobile-link-status-demo"),
               let mac = store.activeTeam?.macs.first {
                let phase = LinkMachine.Phase.connected(.wireGuard, .direct, rttMillis: 27)
                let status = phase.statusLine(macName: mac.name, media: .up(.turn, rttMillis: 30))
                let detail = phase.diagnosticLine(macName: mac.name, media: .up(.turn, rttMillis: 30))
                if store.macLinkStatus[mac.id] != status { store.macLinkStatus[mac.id] = status }
                if store.macLinkDiagnostics[mac.id] != detail { store.macLinkDiagnostics[mac.id] = detail }
            }
            // The same for a link a network blocks (`network_blocked`, NetworkBlock): `blocked`, `tls`
            // or `update` names the relay's answer (`-cmux-mobile-link-block-demo tls`).
            if auth.isMock, let cause = UserDefaults.standard.string(forKey: "cmux-mobile-link-block-demo"),
               let mac = store.activeTeam?.macs.first {
                let relay = ["tls": "tls_rejected", "update": "peer_cannot"][cause] ?? "no_answer"
                let block = NetworkBlock(udp: "silent", turn: "no_allocation", relay: relay)
                let phase = LinkMachine.Phase.waiting(.wireGuard, attempt: 3, reason: block.reason, retryIn: .seconds(8))
                store.macLinkStatus[mac.id] = phase.statusLine(macName: mac.name, block: block)
                store.macLinkDiagnostics[mac.id] = phase.diagnosticLine(macName: mac.name, block: block)
            }
            #endif
            if let tab = options.initialTab.flatMap(RootTab.init(rawValue:)) { shell.tab = tab }
            if let page = options.settingsPage.flatMap(SettingsRoute.init(name:)) {
                shell.tab = .settings
                shell.settingsPath = [page]
            }
            return shell
        }
        _shell = State(initialValue: shell)
        self.options = options
        self.live = live
    }

    var body: some View {
        SidebarContainer(
            model: shell.sidebar,
            sidebar: TeamSidebar(store: shell.store, shell: shell, sidebar: shell.sidebar),
            // The container hosts the tabs in their own hosting controller: pass the
            // root's objects across it (Settings → Plan reads the billing model).
            content: ShellTabs(shell: shell).environment(shell.store).environment(billing)
        )
        .ignoresSafeArea()
        #if DEBUG
        .modifier(BillingDemoSheet(billing: billing))
        #endif
        .cmuxMobileToast($shell.toast)
        .modifier(LiveCallHost(shell: shell))
        .sheet(item: $shell.shareURL) { item in
            ShareSheet(url: item.url).presentationDetents([.medium, .large])
        }
        .sheet(item: $shell.cloudChats) { item in
            CloudChatsScreen(shell: shell, attention: item.attention)
        }
        .sheet(item: $shell.messagingChief) { subject in
            ChiefMessageAboutSheet(subject: subject, sending: shell.sendingToChief) { text in shell.sendToChief(text, about: subject) }
        }
        .sheet(item: $shell.messagingChiefText) { draft in
            ChiefMessageAboutSheet(subject: nil, initialText: draft.text, sending: shell.sendingToChief) { text in shell.sendToChief(text) }
        }
        .sheet(item: $shell.editingTeam) { team in
            TeamAppearanceEditor(team: team) { shell.saveAppearance($0, for: team) }
        }
        .sheet(item: $shell.connectedDevices) { item in
            TerminalConnectedDevicesSheet(live: item.live, macID: item.macID, surface: item.surface, service: shell.sizingService)
                .presentationDetents([.medium, .large])
        }
        .alert("Invite to \(shell.invitingTeam?.name ?? "team")", isPresented: Binding(
            get: { shell.invitingTeam != nil },
            set: { if !$0 { shell.invitingTeam = nil } }
        )) {
            TextField("Email", text: $inviteEmail)
                .textInputAutocapitalization(.never)
                .keyboardType(.emailAddress)
            Button("Cancel", role: .cancel) { inviteEmail = "" }
            Button("Send") {
                if let team = shell.invitingTeam { shell.sendInvite(email: inviteEmail, to: team) }
                inviteEmail = ""
            }
                .keyboardShortcut(.defaultAction)
        } message: {
            Text("They'll get an email invitation to join.")
        }
        .onChange(of: shell.live?.followed) { _, followed in
            guard let followed else { return }
            // Followed to another team: the old team's screens close, as on a tap.
            shell.closeTeamScreens()
            shell.toast = CmuxMobileToast(symbol: "desktopcomputer", text: "\(followed.macName) is in \(followed.teamName). Switched to it.")
        }
        .modifier(LinkSettingsObserver(shell: shell))
        // Notification taps: open now, or once the Mac's tree places the tab.
        .onChange(of: NotificationRouter.shared.pending, initial: true) { _, route in
            guard let route else { return }
            if shell.open(route) { NotificationRouter.shared.opened() }
        }
        .modifier(NotificationRouteObserver(shell: shell))
        // A named Home conversation link may arrive before the Mac's Home
        // rows or Cloud Chief are loaded; continue the pending route as those
        // owners publish their identities, instead of opening another Chief.
        .onChange(of: MacHomeFeed.shared.rowsRevision) { _, _ in
            if let route = NotificationRouter.shared.pending, shell.open(route) { NotificationRouter.shared.opened() }
        }
        .onChange(of: ChiefSources.shared.cloud.conversationID) { _, _ in
            if let route = NotificationRouter.shared.pending, shell.open(route) { NotificationRouter.shared.opened() }
        }
        .onChange(of: ChiefSources.shared.mac.conversationID) { _, _ in
            if let route = NotificationRouter.shared.pending, shell.open(route) { NotificationRouter.shared.opened() }
        }
        // Design/terminal P10: remember where the user is; finish a launch
        // restore once the workspace is listed (or its Mac says it is gone).
        // Back to the workspace and tab that were open (P10), once, on the
        // model SwiftUI keeps. Not from `init`: RootView re-creates this view
        // (and a throwaway model) on every update, and a restore there wrote
        // the shared store from each one: an endless update loop at launch.
        // A tapped notification decides where the app opens instead.
        .onAppear {
            if options.restoresLastLocation, NotificationRouter.shared.pending == nil { shell.beginRestore() }
        }
        .onChange(of: shell.lastOpenLocation) { _, location in
            shell.locationChanged(location)
        }
        .modifier(WorkspaceDataObserver(shell: shell))
        .onChange(of: pushKinds, initial: true) { _, preferences in
            PushRegistration.shared.setPreferences(preferences)
        }
        .onAppear {
            LaunchMarks.shared.markNextFrame("shell_frame")
            // The terminal engine starts when the main thread first idles, not in the first terminal tap.
            TerminalEngineWarmup.shared.schedule()
            NotificationRouter.shared.isShowing = { [weak shell] route in shell?.isShowing(route) ?? false }
            // On the model SwiftUI keeps (init also builds throwaway ones).
            FeedRouting.shared.openTerminal = { [weak shell] item in shell?.openTerminal(item) }
        }
        .onChange(of: live.map(ObjectIdentifier.init)) { _, _ in
            shell.attach(live: live)
            // A tapped notification that waited for the link (cold launch) opens now, or waits for its Mac's tree.
            if let route = NotificationRouter.shared.pending, shell.open(route) { NotificationRouter.shared.opened() }
        }
        .task {
            #if DEBUG
            if CommandLine.arguments.contains("-cmux-mobile-team-transparent") { DemoDriver(shell: shell).seedTransparentTeams() }
            KeyboardPinTrace.startIfRequested()
            #endif
            if options.sidebarOpen { shell.sidebar.open() }
            #if DEBUG
            if let demo = options.demo { await DemoDriver(shell: shell).run(demo) }
            await ListStressRig.runIfConfigured(shell: shell)
            await DebugLaunch.run(selectTab: { shell.tab = $0 })
            #endif
        }
    }
}

/// A tapped notification's route that waits (review #4): opened as the Feed
/// once its budget ends, dropped when the person goes elsewhere. Its own
/// modifier, so ShellView's chain stays small enough to type-check.
private struct NotificationRouteObserver: ViewModifier {
    let shell: ShellModel

    func body(content: Content) -> some View {
        content
            .onChange(of: NotificationRouter.shared.expired) { _, _ in
                if let route = NotificationRouter.shared.pending, shell.open(route) { NotificationRouter.shared.opened() }
            }
            .onChange(of: shell.tab) { _, tab in
                if tab != .feed { NotificationRouter.shared.userNavigated() }
            }
    }
}

/// Follows the workspaces and the Macs' data (restore, terminal pages, a
/// waiting notification route). Its own modifier: the reads re-run only this
/// modifier's body, not ShellView's, which rebuilt the drawer, the tabs and
/// every bar's toolbar on each Mac tree update.
private struct WorkspaceDataObserver: ViewModifier {
    let shell: ShellModel

    func body(content: Content) -> some View {
        // Keyed on the store's revision and the active space's Macs, never on the workspaces
        // themselves: comparing every workspace (twice, filtered once more for the active
        // space) ran on each Mac update while the person scrolled any tab.
        content
            .onChange(of: ActiveWorkspacesKey(store: shell.store)) { _, _ in
                shell.continueRestore()
            }
            .onChange(of: shell.store.macData) { _, _ in
                shell.continueRestore()
                // Its Mac answered or went away: open the route, or the Feed.
                if let route = NotificationRouter.shared.pending, shell.open(route) { NotificationRouter.shared.opened() }
            }
            .onChange(of: shell.live?.workspaces.tree?.surfaces ?? [:]) { _, _ in
                shell.terminalTabs.liveDataChanged()
            }
            .onChange(of: shell.store.workspacesRevision) { _, _ in
                // A terminal page shown before the tree arrived (a launch
                // restore) attaches now (design/terminal R1-0).
                shell.terminalTabs.liveDataChanged()
                // A tapped notification waits for its Mac's tree (a cold launch), then opens.
                if let route = NotificationRouter.shared.pending, shell.open(route) { NotificationRouter.shared.opened() }
            }
    }
}

/// What the active space's workspaces depend on, in a few integers and ids: the store's
/// revision (any workspace changed), the active space and its Macs.
private struct ActiveWorkspacesKey: Equatable {
    var revision: Int
    var teamID: String
    var macIDs: [String]

    @MainActor init(store: AppStore) {
        revision = store.workspacesRevision
        teamID = store.activeTeamID
        macIDs = store.activeTeam?.macs.map(\.id) ?? []
    }
}

/// Hands the link the Settings transport and developer path choices, and
/// the app's return to the foreground. Its own modifier so ShellView's
/// chain stays small enough to type-check in a Release build.
private struct LinkSettingsObserver: ViewModifier {
    let shell: ShellModel
    @Environment(\.scenePhase) private var scenePhase
    /// Settings → Developer "Relay only"; read through `DeveloperOptions`,
    /// which ignores it outside DEBUG builds.
    @AppStorage(DeveloperOptions.relayOnlyKey) private var relayOnlyPreference = false
    /// Settings → Developer "Block UDP"; read through `DeveloperOptions`.
    @AppStorage(DeveloperOptions.blockUDPKey) private var blockUDPPreference = false

    func body(content: Content) -> some View {
        content
            .onChange(of: shell.settings.transport) { _, transport in
                shell.live?.setTransport(transport.link)
            }
            .onChange(of: relayOnlyPreference) { _, _ in
                shell.live?.setRelayOnly(DeveloperOptions.relayOnly)
            }
            .onChange(of: blockUDPPreference) { _, _ in
                shell.live?.setBlockUDP(DeveloperOptions.blockUDP)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    shell.live?.foreground()
                    // The content extension's replies, and those waiting for the app.
                    PushReplies.shared.drainOutbox()
                }
                // Inactive (Control Center, a banner, the app switcher's first
                // moment) still shows the page: only the background hides it.
                // Hidden pages stop painting on the Mac and give up the lane.
                StreamedBrowserDirectory.shared.setAppActive(phase != .background)
                // Relative times stop ticking unseen, and read the time at once on return.
                MinuteClock.shared.setActive(phase != .background)
                // The notification preview shows these chats' last messages.
                if phase == .background {
                    shell.live?.background()
                    Task { await PushSnapshots().save() }
                }
            }
    }
}

extension ShellView {
    /// What Settings → Notifications asks the service for.
    var pushKinds: PushRegistration.Preferences {
        PushRegistration.Preferences(kinds: shell.settings.notifyLevel.kinds, mutedMacs: shell.settings.notifyMutedMacs,
                                     previews: shell.settings.notifyPreviews)
    }
}

extension CmuxMobileModel.TransportKind {
    /// The link layer's transport for the Settings choice.
    var link: CmuxMobileTransport.TransportKind {
        switch self {
        case .webrtc: .webRTC
        case .wireguard: .wireGuard
        case .tailscale: .tailnet
        }
    }
}

/// The live Chief call over the signed-in shell: the full-screen call, the
/// pill while it is minimized, and every Call Chief entry point
/// (``ChiefCallLauncher``) routed to ``ShellModel/callChief()``.
private struct LiveCallHost: ViewModifier {
    let shell: ShellModel
    private let call = ChiefLiveCall.shared
    private let voice = AgentVoiceMode.shared

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let session = call.session, call.isMinimized, !session.hasEnded {
                    LiveCallPill(call: call, session: session)
                        .padding(.top, 2)
                        .transition(.move(edge: .top).combined(with: .opacity))
                } else if let session = voice.session {
                    // Voice mode on an agent session: captions, mute and end, over every screen.
                    AgentVoiceBar(mode: voice, session: session)
                        .padding(.top, 2)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(theme.motion.snappy.animation.unlessReduceMotion, value: call.isMinimized)
            .animation(theme.motion.snappy.animation.unlessReduceMotion, value: voice.session?.id)
            .fullScreenCover(isPresented: Binding(
                get: { call.showsScreen },
                set: { if !$0 { call.isMinimized = true } }
            )) {
                if let session = call.session {
                    LiveCallScreen(call: call, session: session) { shell.openChiefCallSettings() }
                }
            }
            .task(id: shell.auth.isSignedIn ? shell.auth.user?.id : nil) {
                let user = shell.auth.isSignedIn ? shell.auth.user : nil
                call.configure(store: shell.store, accountID: user?.id,
                               userName: user?.name.split(separator: " ").first.map(String.init))
                ChiefCallLauncher.shared.handler = { [shell] chief in shell.callChief(chief) }
                voice.install(accountID: user?.id)
                voice.openKeySettings = { [shell] in shell.openChiefCallSettings() }
                // One audio line at a time: voice mode ends a Chief call, a Chief call ends voice mode.
                voice.endOtherAudio = { [call] in call.close() }
                AgentChatLauncher.shared.handler = { [shell] prompt in shell.startAgentChat(prompt: prompt) }
                ChiefMessenger.shared.compose = { [weak shell] subject in shell?.messagingChief = subject }
                ChiefMessenger.shared.composeText = { [weak shell] text in shell?.messagingChiefText = ChiefTextDraft(text: text) }
            }
            .onDisappear {
                ChiefCallLauncher.shared.handler = nil
                voice.install(accountID: nil)
                AgentChatLauncher.shared.handler = nil
                ChiefMessenger.shared.compose = nil
                ChiefMessenger.shared.composeText = nil
            }
    }
}

/// Exactly four tabs: Home, Workspaces, Feed, Settings. The selected tab is
/// `label` (neutral accent), never blue. The bar stays fully visible while
/// content scrolls: it never minimizes to the selected tab's pill. Whether it
/// shows at all is ``ShellModel/showsTabBar(on:)``, set here on each tab's
/// content, outside its stack.
struct ShellTabs: View {
    let shell: ShellModel

    var body: some View {
        @Bindable var shell = shell
        TabView(selection: $shell.tab) {
            Tab("Home", systemImage: "house", value: RootTab.home) {
                HomeScreen(shell: shell)
                    .modifier(TabBarVisibility(shell: shell, tab: .home))
                    .modifier(TabBarProbeHost())
            }
            Tab("Workspaces", systemImage: "square.stack.3d.up", value: RootTab.workspaces) {
                WorkspacesScreen(shell: shell)
                    .newTaskButton(creator: shell.creator, store: shell.store, atRoot: shell.workspacesPath.isEmpty,
                                   started: { shell.startedTask($0) })
                    .modifier(TabBarVisibility(shell: shell, tab: .workspaces))
                    .modifier(TabBarProbeHost())
            }
            .badge(shell.store.attentionCount)
            Tab("Feed", systemImage: "bubble.left.and.text.bubble.right", value: RootTab.feed) {
                FeedTabContent(shell: shell)
                    .newTaskButton(creator: shell.creator, store: shell.store, atRoot: shell.feedPath.isEmpty,
                                   started: { shell.startedTask($0) })
                    .modifier(TabBarVisibility(shell: shell, tab: .feed))
                    .modifier(TabBarProbeHost())
            }
            .badge(FeedStore.shared.needsYouCount)
            Tab("Settings", systemImage: "gearshape", value: RootTab.settings) {
                SettingsScreen(
                    auth: shell.auth,
                    store: shell.store,
                    settings: shell.settings,
                    path: $shell.settingsPath,
                    scrollRequest: shell.settingsScrollTarget,
                    directory: shell.deviceDirectory,
                    sizing: shell.sizingService,
                    callChief: { shell.callChief() },
                    screenSharing: shell.screenSharing,
                    cloudPages: shell.live == nil || ChiefCloudConfig.current(buildSpace: .nightly) == nil ? nil : SettingsCloudPages(
                        machines: { AnyView(CloudMachinesScreen(openChats: { shell.cloudChats = ShellModel.CloudChatsPresentation(attention: nil) })) },
                        automations: { AnyView(CloudAutomationsScreen()) },
                        connectGitHub: { AnyView(GitHubConnectRow()) }
                    ),
                    inviteToTeam: { shell.invite(to: $0) },
                    saveAppearance: { shell.saveAppearance($0, for: $1) }
                ) {
                    SidebarToolbarItem(sidebar: shell.sidebar)
                }
                .modifier(TabBarVisibility(shell: shell, tab: .settings))
                .modifier(TabBarProbeHost())
            }
        }
        .tabBarMinimizeBehavior(.never)
        .tint(theme.colors.label.color)
        .cmuxMobileSensoryFeedback(.selection, trigger: shell.tab)
        // A closed ask's notification leaves Notification Center; only when an ask opens or
        // closes, or the Feed finishes reading its Macs.
        .task(id: NeedsYouNotices.key(FeedStore.shared)) { await NeedsYouNotices.sync(FeedStore.shared) }
    }
}

/// The UI tests' tab bar probe (``TabBarProbe``) in a tab's content, outside
/// its stack; nothing outside DEBUG builds launched with its argument.
private struct TabBarProbeHost: ViewModifier {
    func body(content: Content) -> some View {
        #if DEBUG
        content.overlay(alignment: .topLeading) { TabBarProbe() }
        #else
        content
        #endif
    }
}

/// The Feed tab's content. `ShellTabs` re-renders on every Mac tree update
/// (its badges read the workspaces); this view's only input is the shell
/// model, so the Feed screen is not rebuilt with it.
private struct FeedTabContent: View {
    let shell: ShellModel

    var body: some View {
        @Bindable var shell = shell
        CmuxMobileFeed.FeedScreen(path: $shell.feedPath, reconnect: {
            await shell.live?.reconnectFeeds()
        }) { SidebarToolbarItem(sidebar: shell.sidebar) }
    }
}

#if DEBUG
/// DEBUG launch arguments: `-CmuxMobileDemo chat-feed` runs the Feed + agent chat demo driver;
/// `-CmuxMobileDemo acp-parity` the Feed swipe, artifacts, subagents, checkpoints and handoff driver.
struct DebugLaunch {
    @MainActor
    static func run(selectTab: (RootTab) -> Void) async {
        let arguments = ProcessInfo.processInfo.arguments
        let name: String
        if let index = arguments.firstIndex(of: "-CmuxMobileDemo"), arguments.indices.contains(index + 1) {
            name = arguments[index + 1]
        } else if let picked = DeveloperOptions.launchDemo {
            name = picked
        } else {
            return
        }
        switch name {
        case "chat-feed":
            selectTab(.feed)
            await FeedDemoScript().run()
        case "acp-parity":
            selectTab(.feed)
            await ParityDemoScript().run()
        default:
            break
        }
    }
}
#endif
#endif
