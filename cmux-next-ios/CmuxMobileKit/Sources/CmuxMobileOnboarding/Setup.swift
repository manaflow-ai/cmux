#if os(iOS)
import CmuxMobileAuth
import CmuxMobileDesign
import CmuxMobileModel
import CmuxSpinner
import OSLog
import SwiftUI
import UIKit
import UserNotifications

private let theme = CmuxMobileTheme.standard
private let log = Logger(subsystem: "dev.cmux.mobile", category: "shell")

/// First-run setup after sign-in (SPEC 5.5). Each step is a full page pushed in
/// a `NavigationStack`; progress is implicit. Two moments frame it (`OnboardingMoment`):
/// after a sign-in, the chevron and the person's name over the first page, lifting by
/// itself; after the last page, the chevron once more, then Home.
public struct SetupFlow: View {
    /// A setup step. `createTeam` is pushed from the space choice, never planned.
    /// `intro` (the screenshot strip) opens setup whenever setup has
    /// anything else to ask; the last planned page ends it on Home.
    /// `permissions` (T14 prototype) only with `devswitch.onboarding.permissions` on.
    public enum Step: String, Hashable, Sendable, CaseIterable {
        case intro, team, pairMac, notifications, plan, createTeam, permissions
    }

    /// The billing page, drawn by the host (CmuxMobileShell owns billing): planned only for
    /// a build that sells plans in the app, and skipped at the moment setup would show it
    /// when the account can't buy (on a paid plan, billed on the web or by a team, or the
    /// App Store sells nothing to this build).
    public struct PlanPage {
        let view: @MainActor (_ next: @escaping () -> Void) -> AnyView
        let skips: @MainActor () -> Bool

        public init(skips: @escaping @MainActor () -> Bool, view: @escaping @MainActor (_ next: @escaping () -> Void) -> AnyView) {
            self.view = view
            self.skips = skips
        }
    }

    let steps: [Step]
    let auth: CmuxMobileAuthModel
    let store: AppStore
    /// The user picked a team: live data moves to it.
    let teamPicked: (String) -> Void
    /// The user picked their personal space: live data moves to it.
    let personalPicked: () -> Void
    /// The user created a team: live data moves to it.
    let teamCreated: (AppStore.AccountTeam) -> Void
    /// Signs out to Welcome, to start over with another account.
    let signOut: () -> Void
    let finish: () -> Void
    /// The chosen space's online Macs and where each stands on this iPhone, read on
    /// Connect your Mac (it waits until one allows the phone).
    let approvals: @MainActor () -> [MacApproval]
    /// Connect your Mac is on screen: every online Mac in the space is asked to allow this
    /// iPhone, not only the one the phone would focus.
    let askMacs: () -> Void
    /// Asks a Mac that refused this iPhone again, or redials one it can't reach.
    let askAgain: (String) -> Void
    /// Continue on Connect your Mac: the shell opens on a Mac that allowed this iPhone (the
    /// focused Mac may be one that hasn't answered).
    let useAllowedMac: () -> Void
    let planPage: PlanPage?
    @State private var path: [Step]
    /// `steps` as of the latest update. A page's `next` can run on a copy of
    /// this view from before the plan was fixed (the fleet's push probe: plan
    /// [team, pairMac, notifications] logged, yet Connect your Mac ended setup
    /// on the default [team, pairMac]); state reads the current value.
    @State private var plan: [Step]?
    /// The page whose Sign out asked to confirm: its footer's button anchors the
    /// confirmation (a dialog on the whole stack floated mid-page, Aziz 2026-11-18).
    @State private var signOutFrom: String?
    /// The arrival moment (after a sign-in in this launch): up, lifting, or gone.
    @State private var arrival: Arrival
    /// The finish moment is up: setup's last page is done, and Home comes next.
    @State private var finishCopy: OnboardingMomentCopy?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Arrival { case showing, leaving, gone }

    /// How long the arrival moment stays before it lifts, and how long it takes to lift.
    static let arrivalHold: Duration = .milliseconds(1450)
    static let arrivalLift: Duration = .milliseconds(500)
    /// How long the finish moment stays before Home fades in over it.
    static let finishHold: Duration = .milliseconds(1250)

    public init(
        steps: [Step], auth: CmuxMobileAuthModel, store: AppStore,
        greets: Bool = false,
        signOut: @escaping () -> Void = {},
        teamPicked: @escaping (String) -> Void = { _ in },
        personalPicked: @escaping () -> Void = {},
        teamCreated: @escaping (AppStore.AccountTeam) -> Void = { _ in },
        initialStep: Step? = nil,
        approvals: @escaping @MainActor () -> [MacApproval] = { [] },
        askMacs: @escaping () -> Void = {},
        askAgain: @escaping (String) -> Void = { _ in },
        useAllowedMac: @escaping () -> Void = {},
        planPage: PlanPage? = nil,
        finish: @escaping () -> Void
    ) {
        self.planPage = planPage
        // `greets`: the person signed in during this launch, so setup opens on the arrival
        // moment. A launch that resumes setup (already signed in) opens on its page.
        #if DEBUG
        let opensGreeting = greets || Self.heldMoment == "arrival"
        #else
        let opensGreeting = greets
        #endif
        _arrival = State(initialValue: opensGreeting ? .showing : .gone)
        self.steps = steps
        self.auth = auth
        self.store = store
        self.teamPicked = teamPicked
        self.personalPicked = personalPicked
        self.teamCreated = teamCreated
        self.signOut = signOut
        self.finish = finish
        self.approvals = approvals
        self.askMacs = askMacs
        self.askAgain = askAgain
        self.useAllowedMac = useAllowedMac
        // DEBUG captures (`-cmux-mobile-setup-step NAME`) open on a later page with
        // the pages before it on the stack, so Back works as it does after taps.
        _path = State(initialValue: initialStep.map { Self.path(to: $0, in: steps) } ?? [])
    }

    /// Whether setup should ask for notifications: only a build that can
    /// receive pushes from the Macs, and only while the system has not asked.
    /// (Chief's local alerts ask in context, on the first message to Chief.)
    /// A DEBUG build (a dev build on a phone, a simulator) asks without pushes
    /// too, so it walks the same setup as the TestFlight and App Store builds,
    /// which have them (Aziz 2026-12-01: keep this page); it gets Chief's local
    /// alerts and never asks for a push token.
    public static func asksForNotifications() async -> Bool {
        #if !DEBUG
        guard BuildCapabilities.current.push else { return false }
        #endif
        return await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .notDetermined
    }

    public var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let first = steps.first { page(first) } else { theme.colors.bg.color.ignoresSafeArea() }
            }
            // On every setup page, loading and failure included: who is signed
            // in, and a way back to Welcome to start over. Inset per page: on
            // the stack, pushed pages did not leave room for it and the footer
            // sat over the bottom of Continue (terminal review round 4).
            .safeAreaInset(edge: .bottom, spacing: 0) { accountFooter(on: steps.first?.rawValue ?? "root") }
            // Setup's first page has nothing to type in: a keyboard over it is sign-in's, going down
            // with the email sheet. Laid out under it, the page holds still as the sheet slides away;
            // laid out above it, the page grew as the keyboard went (T48, `SignInHandoffUITests`).
            // Here, in the stack's root page: the stack's own pages each avoid the keyboard.
            .ignoresSafeArea(steps.first == .intro ? .keyboard : [], edges: .bottom)
            .navigationDestination(for: Step.self) { step in
                page(step).safeAreaInset(edge: .bottom, spacing: 0) { accountFooter(on: step.rawValue) }
            }
        }
        .tint(theme.colors.label.color)
        // The first page holds its entrance until the arrival moment lifts.
        .environment(\.onboardingStageHeld, arrival == .showing)
        // A moment over the page is the screen: the page under it is not read or reached.
        .accessibilityHidden(arrival == .showing || finishCopy != nil)
        .overlay {
            if arrival != .gone {
                OnboardingMoment(kind: .arrival,
                                 copy: .arrival(name: auth.greetingName, email: auth.user?.email),
                                 leaving: arrival == .leaving,
                                 tapped: liftArrival)
                    // Sign-in's keyboard is still going down under it (the email route): laid out
                    // above the keyboard, the moment slid as the keyboard went.
                    .ignoresSafeArea(.keyboard)
                    .accessibilityIdentifier("setup.arrival")
            }
        }
        .overlay {
            if let finishCopy {
                OnboardingMoment(kind: .finish, copy: finishCopy)
                    .transition(.opacity)
                    .accessibilityIdentifier("setup.finish")
            }
        }
        // The arrival's own length: it stays `arrivalHold`, lifts over `arrivalLift`, and is gone.
        // Tied to the view, so a sign-out in the middle ends it.
        .task(id: arrival) {
            switch arrival {
            case .showing:
                #if DEBUG
                // A held moment (captures) stays up until a tap.
                if Self.heldMoment == "arrival" { return }
                #endif
                try? await Task.sleep(for: arrivalStay)
                guard !Task.isCancelled else { return }
                liftArrival()
            case .leaving:
                try? await Task.sleep(for: Self.arrivalLift)
                guard !Task.isCancelled else { return }
                arrival = .gone
            case .gone:
                break
            }
        }
        // The finish's own length, then setup ends. Tied to the view: a sign-out while it shows
        // ends it, and setup is not marked done for the next account.
        .task(id: finishCopy) {
            guard finishCopy != nil else { return }
            #if DEBUG
            if Self.heldMoment == "finish" { return }
            #endif
            try? await Task.sleep(for: reduceMotion ? .milliseconds(900) : Self.finishHold)
            guard !Task.isCancelled else { return }
            finish()
        }
        #if DEBUG
        .task {
            // A held finish (captures) comes up at once and never ends setup.
            if Self.heldMoment == "finish" { finishCopy = .finish(readyMac: readyMac) }
        }
        #endif
        .onChange(of: steps, initial: true) { _, steps in plan = steps }
        #if DEBUG
        .onChange(of: DemoDirector.shared.serial) {
            switch DemoDirector.shared.command {
            case .setupSignOut: signOutFrom = (path.last ?? steps.first)?.rawValue ?? "root"
            case .setupConfirmSignOut: signOutFrom = nil; signOut()
            default: break
            }
        }
        #endif
        #if DEBUG
        // A screen demo (`-CmuxMobileDemo chat-feed`, …) on a fresh install skips setup in
        // Personal, so its driver never waits here. The onboarding demo drives setup itself.
        .task {
            guard let demo = Self.launchDemoName, demo != "onboarding" else { return }
            if steps.contains(.team) {
                store.selectPersonalSpace()
                personalPicked()
            }
            finish()
        }
        #endif
    }

    /// How long the arrival stays before it lifts by itself. VoiceOver reads the greeting and
    /// the account through first.
    private var arrivalStay: Duration {
        if UIAccessibility.isVoiceOverRunning { return .milliseconds(4000) }
        return reduceMotion ? .milliseconds(1100) : Self.arrivalHold
    }

    /// The arrival moment lifts (by itself after its hold, or at a tap) while the page under it
    /// starts its entrance.
    private func liftArrival() {
        guard arrival == .showing else { return }
        withAnimation(reduceMotion ? theme.motion.snap.animation : theme.motion.gentle.animation) { arrival = .leaving }
        AccessibilityNotification.ScreenChanged().post()
    }

    /// The Mac that allowed this iPhone, for the finish moment's line.
    private var readyMac: String? { approvals().filter { $0.state == .allowed }.map(\.name).min() }

    /// Setup's last page is done: the finish moment comes up over it, stays `finishHold`, and
    /// then setup ends (the root fades Home in over the moment). A second call changes nothing.
    private func finishWithMoment() {
        guard finishCopy == nil else { return }
        theme.haptics.success()
        withAnimation(reduceMotion ? theme.motion.snap.animation : theme.motion.smooth.animation) {
            finishCopy = .finish(readyMac: readyMac)
        }
        AccessibilityNotification.ScreenChanged().post()
    }

    #if DEBUG
    private static var heldMoment: String? { OnboardingCapture.held }

    private static var launchDemoName: String? {
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-CmuxMobileDemo"), arguments.indices.contains(index + 1) { return arguments[index + 1] }
        return DeveloperOptions.launchDemo
    }
    #endif

    private func accountFooter(on page: String) -> some View {
        HStack(spacing: 6) {
            if let email = auth.user?.email, !email.isEmpty {
                Text("Signed in as \(email)")
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("·")
            }
            Button("Sign out") { signOutFrom = page }
                .fontWeight(.semibold)
                .foregroundStyle(theme.colors.label)
                .accessibilityIdentifier("setup.sign-out")
                // On the button, so the confirmation opens from it. Each page's footer
                // presents only its own, or the root page's would also present under
                // a pushed one.
                .confirmationDialog(
                    "Sign out and start over?",
                    isPresented: Binding(
                        get: { signOutFrom == page },
                        set: { if !$0, signOutFrom == page { signOutFrom = nil } }
                    ),
                    titleVisibility: .visible
                ) {
                    Button("Sign Out", role: .destructive) {
                        theme.haptics.warning()
                        signOutFrom = nil
                        signOut()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("You can sign in again with this or another account.")
                }
        }
        .font(theme.type.meta)
        .foregroundStyle(theme.colors.label2)
        // A long address truncates inside the margins, not at the screen's edges.
        .padding(.horizontal, theme.metrics.sideMargin)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .background(theme.colors.bg.color.ignoresSafeArea())
    }

    @ViewBuilder private func page(_ step: Step) -> some View {
        switch step {
        case .intro: IntroStep(next: { advance(from: .intro) })
        case .team:
            TeamStep(auth: auth, store: store, picked: teamPicked, personal: personalPicked,
                     create: { path.append(.createTeam) }, next: { advance(from: .team) })
        case .createTeam:
            CreateTeamPage(auth: auth, created: teamCreated) {
                // Back from the next page returns to the choice, not the form.
                path.removeAll { $0 == .createTeam }
                advance(from: .team)
            }
        case .pairMac:
            PairMacStep(email: auth.user?.email, store: store, approvals: approvals, askMacs: askMacs, askAgain: askAgain,
                        useAllowedMac: useAllowedMac, demoMacReady: auth.isReviewDemo, next: { advance(from: .pairMac) })
        case .notifications: NotificationsStep(next: { advance(from: .notifications) })
        case .permissions:
            // The variant the switch picks; a capture that asks for the page by name with the switch off gets
            // the checklist. Every Mac of the account, as Settings' per-Mac pages list them.
            PermissionsOnboardingPage(model: PermissionsOnboardingModel(
                variant: PermissionsOnboardingVariant.current() ?? .checklist,
                macs: MacRoster.acrossTeams(store.teams, activeTeamID: store.activeTeamID)
            )) { _ in advance(from: .permissions) }
        case .plan:
            if let planPage { planPage.view { advance(from: .plan) } } else { Color.clear.onAppear { advance(from: .plan) } }
        }
    }

    private func advance(from step: Step) {
        // Only the page on top moves on: a second tap mid-push, or a demo command a page under
        // the top one also hears, would push the next page twice.
        guard (path.last ?? steps.first) == step || (step == .team && path.last == .createTeam) else { return }
        // Setup is ending: its last page takes no second tap.
        guard finishCopy == nil else { return }
        let steps = plan ?? self.steps
        var next = Self.step(after: step, in: steps)
        if next == .plan, planPage?.skips() ?? true { next = Self.step(after: .plan, in: steps) }
        let said = "setup: after \(step), \(next.map { "\($0)" } ?? "done") (plan \(steps))"
        log.info("\(said, privacy: .public)")
        guard let next else {
            finishWithMoment()
            return
        }
        path.append(next)
    }

    /// The planned step after `step`, in setup's order. The plan is fixed once
    /// the team list loads, which can be after the user has moved on: a page
    /// the final plan dropped (Connect your Mac, when a Mac turned out to be
    /// online) still leads to the steps planned after it, such as
    /// notifications, instead of ending setup.
    nonisolated static func step(after step: Step, in steps: [Step]) -> Step? {
        guard let rank = order.firstIndex(of: step) else { return nil }
        return steps.first { (order.firstIndex(of: $0) ?? -1) > rank }
    }

    /// Setup's pages in the order they can appear.
    public nonisolated static let order: [Step] = [.intro, .team, .createTeam, .pairMac, .permissions, .notifications, .plan]

    /// Setup's plan for an account: the space choice when it has no team or
    /// several, Connect your Mac until a Mac in the space has allowed this
    /// iPhone (`macReady`), notifications while the system has not asked. When
    /// any of those is asked, setup opens with the intro and ends on Home after
    /// the last of them; when none is, there is no setup at all (a returning
    /// account on this phone). `sellsPlans`: the build sells plans in the app;
    /// the plans page then comes last, never on its own. `permissions`: the
    /// permissions page's variant (`devswitch.onboarding.permissions`, nil when
    /// off): after Connect your Mac, in place of the notifications page when the
    /// variant asks for notifications itself; never on its own either, so a
    /// returning account still sees no setup.
    public nonisolated static func plan(teamCount: Int, macReady: Bool, asksNotifications: Bool, sellsPlans: Bool = false,
                                        permissions: PermissionsOnboardingVariant? = nil) -> [Step] {
        var core: [Step] = []
        if teamCount != 1 { core.append(.team) }
        if !macReady { core.append(.pairMac) }
        if asksNotifications { core.append(.notifications) }
        guard !core.isEmpty else { return [] }
        if let permissions {
            if permissions.asksForNotifications { core.removeAll { $0 == .notifications } }
            core.insert(.permissions, at: core.firstIndex(of: .notifications) ?? core.endIndex)
        }
        return [.intro] + core + (sellsPlans ? [.plan] : [])
    }

    /// DEBUG captures of one page (`-cmux-mobile-setup-step NAME`): every page in setup's order, so Back walks
    /// them all. The plans page only for a build that sells plans, the permissions page only with its switch on
    /// (or when the capture asks for it by name), as in a real plan.
    public nonisolated static func captureSteps(sellsPlans: Bool, permissions: Bool) -> [Step] {
        order.filter { $0 != .createTeam && ($0 != .plan || sellsPlans) && ($0 != .permissions || permissions) }
    }

    /// The stack that shows `step` with the planned pages before it under it
    /// (the root is `steps.first`, so it is not on the path).
    public nonisolated static func path(to step: Step, in steps: [Step]) -> [Step] {
        guard let index = steps.firstIndex(of: step), index > 0 else { return [] }
        return Array(steps[1...index])
    }
}

/// A setup page (SPEC 5.5, "One stage"). Two shapes:
/// - a symbol page (the default): a 40 pt symbol, the title under it, the content, all
///   centered as one block;
/// - a hero page (`subtitle` given): the heading at the top (`OnboardingHeading`),
///   then the hero and the content centered in the room under it, as on the tour.
/// The actions sit 24 pt above the account footer on both. The page arrives in order:
/// heading, hero, content (`onboardingReveal`); the actions are there from the first frame, so a
/// tap never waits on the entrance.
struct SetupPage<Header: View, Content: View, Actions: View>: View {
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey?
    @ViewBuilder let header: () -> Header
    @ViewBuilder let content: () -> Content
    @ViewBuilder let actions: () -> Actions
    @State private var shown = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if subtitle != nil { hero } else { symbol }
            VStack(spacing: 10) { actions() }
                .padding(.top, 12)
                .padding(.bottom, 24)
        }
        .padding(.horizontal, theme.metrics.sideMargin)
        .background(theme.colors.bg.color.ignoresSafeArea())
        .onboardingEntrance($shown)
    }

    private var symbol: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header().frame(maxWidth: .infinity)
                    .onboardingReveal(0, shown: shown)
                Text(title)
                    .font(theme.type.sidebarTitle)
                    .foregroundStyle(theme.colors.label)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 20)
                    .onboardingReveal(1, shown: shown)
                content()
                    .frame(maxWidth: .infinity)
                    .padding(.top, 24)
                    .onboardingReveal(2, shown: shown)
            }
            .padding(.top, 24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center, for: .alignment)
    }

    private var hero: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    OnboardingHeading(Text(title), subtitle: subtitle.map { Text($0) })
                        .padding(.top, 4)
                        .onboardingReveal(0, shown: shown)
                    // The hero and the content sit in the middle of the room under the heading;
                    // a page too tall for the screen scrolls, the gaps at their least.
                    Spacer(minLength: 24)
                    header().frame(maxWidth: .infinity)
                        .onboardingReveal(2, shown: shown)
                    if Content.self != EmptyView.self {
                        content()
                            .frame(maxWidth: .infinity)
                            .padding(.top, 24)
                            .onboardingReveal(3, shown: shown)
                    }
                    Spacer(minLength: 16)
                }
                .frame(minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

extension SetupPage where Header == SetupSymbol {
    init(symbol: String, title: LocalizedStringKey, @ViewBuilder content: @escaping () -> Content, @ViewBuilder actions: @escaping () -> Actions) {
        self.init(title: title, header: { SetupSymbol(name: symbol) }, content: content, actions: actions)
    }
}

struct SetupSymbol: View {
    let name: String

    var body: some View {
        Image(systemName: name)
            .font(.system(size: 40, weight: .regular))
            .foregroundStyle(theme.colors.label)
            .accessibilityHidden(true)
    }
}

/// "Choose a space" (design spec, section 5): the title and Personal from the
/// first frame, the account's teams under it (skeleton rows while they load,
/// an inline retry if they can't), and "Create a team" once they're known.
/// An empty list before the answer is "not loaded", never "no teams", so
/// "Create a team" never shows as a placeholder.
private struct TeamStep: View {
    let auth: CmuxMobileAuthModel
    let store: AppStore
    let picked: (String) -> Void
    let personal: () -> Void
    let create: () -> Void
    let next: () -> Void
    @State private var isRetrying = false
    /// "Create a team" arrives 0.1 s after the team rows (its own fade: a
    /// nested transition would not run inside the rows' insertion).
    @State private var showsCreate = false
    /// The page's entrance has started (`onboardingEntrance`).
    @State private var shown = false

    private enum Phase: Hashable { case loading, failed, loaded }

    private var phase: Phase {
        switch auth.teamList.phase {
        case .loading: .loading
        case .failed: .failed
        case .loaded: .loaded
        }
    }

    /// The account's teams, the personal space aside (it has its own row).
    private var teams: [Team] { store.teams.filter { !$0.id.hasPrefix("personal-") } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                OnboardingHeading(Text("Choose a space"), subtitle: Text("Your Macs appear in their signed-in space."))
                    .padding(.horizontal, theme.metrics.sideMargin)
                    .padding(.top, 4)
                    .padding(.bottom, 24)
                    .onboardingReveal(0, shown: shown)
                VStack(spacing: 0) {
                    row(action: pickPersonal) { personalRow }
                        .accessibilityIdentifier("setup.teams.personal")
                    ZStack(alignment: .top) {
                        switch phase {
                        case .loading:
                            SkeletonList(rows: 2, leadingSquare: theme.metrics.teamAvatar, delay: .zero)
                                .transition(.opacity)
                                .accessibilityIdentifier("setup.teams.loading")
                        case .failed:
                            failedRow
                                .transition(.opacity)
                                .accessibilityIdentifier("setup.teams.failed")
                        case .loaded:
                            VStack(spacing: 0) {
                                ForEach(teams) { team in
                                    let presence = team.macDots()
                                    row(action: { pick(team) }) {
                                        SidebarTeamRow(
                                            name: team.name, colorHex: team.appearance.colorHex, emoji: team.appearance.emoji,
                                            transparent: team.appearance.isTransparent,
                                            dots: presence.dots, overflow: presence.overflow,
                                            onlineCount: team.listedMacs.filter(\.isOnline).count, isSelected: false
                                        )
                                    }
                                }
                                row(action: create) { createRow }
                                    .opacity(showsCreate ? 1 : 0)
                                    .allowsHitTesting(showsCreate)
                                    .accessibilityIdentifier("setup.teams.create")
                            }
                            .transition(.opacity)
                        }
                    }
                }
                .animation(theme.motion.smooth.animation.unlessReduceMotion, value: phase)
                .onboardingReveal(2, shown: shown)
            }
        }
        .onboardingEntrance($shown)
        .onChange(of: phase, initial: true) { _, phase in
            guard phase == .loaded else {
                showsCreate = false
                return
            }
            withAnimation(theme.motion.smooth.animation.delay(0.1).unlessReduceMotion) { showsCreate = true }
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(theme.colors.bg.color.ignoresSafeArea())
        .accessibilityIdentifier("setup.teams.choose")
        #if DEBUG
        .onChange(of: DemoDirector.shared.serial) {
            if case .setupPickTeam(let index) = DemoDirector.shared.command {
                if index == 0 { pickPersonal() } else if teams.indices.contains(index - 1) { pick(teams[index - 1]) }
            }
        }
        #endif
    }

    private func row<Label: View>(action: @escaping () -> Void, @ViewBuilder label: () -> Label) -> some View {
        Button(action: action, label: label)
            .buttonStyle(.cmuxPressFill)
            .padding(.horizontal, theme.metrics.selectedRowInset)
    }

    /// Personal needs only the signed-in user, so it is never a skeleton.
    private var personalRow: some View {
        let space = store.teams.first { $0.id.hasPrefix("personal-") }
        let presence = space?.macDots() ?? (dots: [], overflow: 0)
        return HStack(spacing: 12) {
            // The personal space looks the same here as in the sidebar: its
            // own avatar once the account has it, a person until then.
            if let space {
                TeamAvatar(name: space.name, colorHex: space.appearance.colorHex, emoji: space.appearance.emoji,
                           size: theme.metrics.teamAvatar, transparent: space.appearance.isTransparent)
            } else {
                Image(systemName: "person.fill")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(theme.colors.label)
                    .frame(width: theme.metrics.teamAvatar, height: theme.metrics.teamAvatar)
                    .background(theme.colors.fillSelected, in: .rect(cornerRadius: theme.metrics.teamAvatarRadius, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("Personal")
                    .font(theme.type.rowTitle)
                    .foregroundStyle(theme.colors.label)
                HStack(spacing: 8) {
                    Text("Just you").font(theme.type.meta).foregroundStyle(theme.colors.label2)
                    if !presence.dots.isEmpty { MacPresenceDots(dots: presence.dots, overflow: presence.overflow) }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, theme.metrics.sideMargin - theme.metrics.selectedRowInset)
        .frame(minHeight: theme.metrics.teamRowHeight)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private var createRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "plus")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(theme.colors.label)
                .frame(width: theme.metrics.teamAvatar, height: theme.metrics.teamAvatar)
                .overlay {
                    RoundedRectangle(cornerRadius: theme.metrics.teamAvatarRadius, style: .continuous)
                        .strokeBorder(theme.colors.separator, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                }
            Text("Create a team")
                .font(theme.type.rowTitle)
                .foregroundStyle(theme.colors.label)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, theme.metrics.sideMargin - theme.metrics.selectedRowInset)
        .frame(minHeight: theme.metrics.teamRowHeight)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    /// A failed team list doesn't block setup: Personal stays selectable.
    private var failedRow: some View {
        HStack(spacing: 12) {
            Text("Couldn't load your teams.")
                .font(theme.type.rowSubtitle)
                .foregroundStyle(theme.colors.label2)
            Spacer(minLength: 0)
            if isRetrying {
                CmuxSpinner().controlSize(.small)
            } else {
                Button("Retry", action: retry)
                    .font(theme.type.rowSubtitle.weight(.semibold))
                    .foregroundStyle(theme.colors.label)
                    .frame(minHeight: 44)
            }
        }
        .padding(.horizontal, theme.metrics.sideMargin)
        .frame(minHeight: theme.metrics.teamRowHeight)
    }

    private func retry() {
        isRetrying = true
        Task {
            await auth.retryTeams()
            isRetrying = false
        }
    }

    private func pickPersonal() {
        theme.haptics.selection()
        // Picking Personal must leave Personal active: the store selects it
        // here when it lists it (with no live coordinator, nothing else
        // would, and the previous team stayed active), and the live
        // coordinator adds it when it isn't listed yet.
        store.selectPersonalSpace()
        personal()
        next()
    }

    private func pick(_ team: Team) {
        store.selectTeam(team.id)
        theme.haptics.selection()
        picked(team.id)
        Task { await auth.selectTeam(team.id) }
        next()
    }
}

/// "Create your team", pushed from the space choice (Back returns to it).
private struct CreateTeamPage: View {
    let auth: CmuxMobileAuthModel
    let created: (AppStore.AccountTeam) -> Void
    let next: () -> Void
    @State private var name = ""
    @State private var isCreating = false
    @State private var error: String?

    var body: some View {
        SetupPage(symbol: "person.2", title: "Create your team") {
            VStack(alignment: .leading, spacing: 10) {
                TextField("Team name", text: $name)
                    // Names are code-like: no autocorrect, no capitals (full verify D5).
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .font(theme.type.body)
                    .cmuxMobileInputField()
                    .onSubmit(create)
                if let error { Text(error).font(theme.type.meta).foregroundStyle(theme.colors.dangerText) }
            }
        } actions: {
            PrimaryCapsule("Create team", isLoading: isCreating) { create() }
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .accessibilityIdentifier("setup.teams.create-page")
    }

    private func create() {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty, !isCreating else { return }
        isCreating = true
        error = nil
        Task {
            defer { isCreating = false }
            do {
                let team = try await auth.createTeam(named: name)
                created(team)
                theme.haptics.success()
                next()
            } catch {
                self.error = CmuxMobileAuthModel.message(for: error) ?? "Couldn't create the team."
                theme.haptics.error()
            }
        }
    }
}

/// "Connect your Mac": no pairing code. A Mac signed in to the same account
/// with iPhone connections allowed appears by itself, in whichever team or
/// personal space it uses: live discovery moves the phone to that team. The
/// page then asks every online Mac in the space to allow this iPhone, lists
/// each one's answer, and offers Continue once one has allowed it, so the app
/// is ready to use when setup ends. The welcome's art waits with it: a 1.5 s
/// faint thread and dot every 2.4 s, then the ride and the chevron's bloom
/// when a Mac allows the phone.
private struct PairMacStep: View {
    let email: String?
    let store: AppStore
    let approvals: @MainActor () -> [MacApproval]
    let askMacs: () -> Void
    let askAgain: (String) -> Void
    let useAllowedMac: () -> Void
    /// The App Review demo account: its demo Mac is ready from the start (it has no live link
    /// and counts as allowed), so the page shows only that Mac's ready row, with no numbered
    /// steps, and Continue. Every other account sees the steps and waits for a Mac's answer.
    let demoMacReady: Bool
    let next: () -> Void
    /// When a Mac allowed the phone (the art's ride starts then).
    @State private var foundAt: Date?
    /// A Mac had already allowed the phone when the page opened: the art starts settled.
    @State private var foundAtStart = false
    @State private var waitingSince = Date.now
    /// The ride and bloom are playing.
    @State private var riding = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Read here, so the page follows each Mac's answer (live state is observable).
        let approvals = approvals()
        let ready = MacApproval.anyAllowed(approvals)
        SetupPage(title: "Connect your Mac", subtitle: "No pairing code. Your Mac asks, you allow.") {
            art(ready: ready)
        } content: {
            ConnectMacSteps(email: email, onlineMac: approvals.first?.name,
                            teamName: store.teams.count > 1 ? store.activeTeam?.name : nil,
                            noMacsForAccount: store.accountMacCount == 0,
                            approvals: approvals, askAgain: askAgain, showsSteps: !(demoMacReady && ready))
        } actions: {
            // One button for both states (D6): see `PairMacCallToAction`. Its
            // label and style change in place; nothing is inserted or removed,
            // so a press in flight when a Mac allows the phone still fires.
            let cta = PairMacCallToAction(macReady: ready)
            Button { perform(cta.action) } label: {
                Text(LocalizedStringKey(cta.title))
            }
            .buttonStyle(PairMacCTAStyle(emphasis: cta.emphasis))
            .accessibilityIdentifier(PairMacCallToAction.accessibilityIdentifier)
            .animation(theme.motion.snappy.animation.unlessReduceMotion, value: cta.emphasis)
        }
        .onAppear {
            foundAtStart = ready
            askMacs()
        }
        .onChange(of: ready) { _, ready in
            guard ready else {
                // No Mac allows the phone now (it went offline, or refused on a retry): back to waiting.
                foundAt = nil
                foundAtStart = false
                waitingSince = .now
                return
            }
            guard foundAt == nil, !foundAtStart else { return }
            foundAt = .now
            riding = true
            theme.haptics.success()
            // VoiceOver hears the flip the haptic marks: the row and the button changed in place.
            if let mac = self.approvals().filter({ $0.state == .allowed }).min(by: { $0.name < $1.name }) {
                AccessibilityNotification.Announcement(String(localized: "\(mac.name) is ready. Continue is available.")).post()
            }
        }
        .task(id: foundAt) {
            // Stops the art's clock once the bloom has settled: a bounded
            // animation length, not synchronization.
            guard foundAt != nil else { return }
            try? await Task.sleep(for: .seconds(WelcomeArt.introDuration - WelcomeArt.rideStart + 0.1))
            if !Task.isCancelled { riding = false }
        }
        #if DEBUG
        .onChange(of: DemoDirector.shared.serial) { if DemoDirector.shared.command == .setupNotNow { next() } }
        #endif
    }

    /// Resolved at touch-up from the state then; every state advances.
    private func perform(_ action: PairMacCallToAction.Action) {
        switch action {
        case .advance:
            // Leaving with a Mac that allowed the phone: Home opens on that Mac.
            if MacApproval.anyAllowed(approvals()) { useAllowedMac() }
            next()
        }
    }

    /// The settled devices while waiting (Reduce Motion: no pulses), then
    /// the ride and the bloom from the welcome's intro.
    private func art(ready: Bool) -> some View {
        let settled = foundAtStart || (reduceMotion && ready)
        let waiting = !settled && foundAt == nil && !reduceMotion
        // Frames only while something moves: every display frame during the
        // ride, the 1.5 s pulse of each 2.4 s wait cycle (none in the 0.9 s
        // gap), one frame when settled (S6, `ConnectMacArtSchedule`).
        let schedule = ConnectMacArtSchedule(mode: riding ? .riding
            : waiting ? .pulses(since: waitingSince, period: 2.4, active: WelcomeArt.IdleStyle.waiting.duration)
            : .still)
        return TimelineView(schedule) { context in
            let t: Double = {
                if settled { return .infinity }
                if let foundAt { return WelcomeArt.rideStart + context.date.timeIntervalSince(foundAt) }
                return WelcomeArt.rideStart
            }()
            let idle: Double? = {
                guard waiting else { return nil }
                let u = context.date.timeIntervalSince(waitingSince).truncatingRemainder(dividingBy: 2.4)
                return u < WelcomeArt.IdleStyle.waiting.duration ? u : nil
            }()
            WelcomeArt(t: t, idle: idle, idleStyle: .waiting, width: 200)
        }
    }
}

/// The pair-Mac step's button in both states (D6): the primary capsule when a
/// Mac is online, plain text while waiting. One view tree in both, with the
/// capsule's fill faded rather than removed and a full-width, 52 pt hit shape
/// in both states, so a state change never replaces or shrinks the hit target
/// under a finger.
private struct PairMacCTAStyle: ButtonStyle {
    let emphasis: PairMacCallToAction.Emphasis

    func makeBody(configuration: Configuration) -> some View {
        let primary = emphasis == .primary
        let pressed = configuration.isPressed
        configuration.label
            .font(theme.type.cta)
            .foregroundStyle(primary ? theme.colors.neutralOnAccent : theme.colors.label)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, theme.metrics.ctaInlinePadding)
            // Grows with Dynamic Type instead of clipping its label.
            .padding(.vertical, 12)
            .frame(minHeight: CmuxMobileCapsuleSize.large.height)
            // Held: the pressed wash over the fill; the label never dims or shrinks.
            .cmuxMobilePressFill(pressed, rest: AnyShapeStyle(theme.colors.neutralAccent.color.opacity(primary ? 1 : 0)), in: Capsule())
            .contentShape(.rect)
    }
}

/// Notification priming before the system prompt: real cmux notifications
/// (`NotificationsShot`), what they are for, and the ask. Planned for builds
/// that can receive pushes (and DEBUG builds), while the system has not asked yet.
/// Allowed: the button becomes "Notifications on" for a beat, so the choice is
/// seen to land, then setup moves on. Refused, or Not now: setup moves on at once.
private struct NotificationsStep: View {
    let next: () -> Void
    /// The person allowed notifications: the confirmation shows, then the page leaves.
    @State private var confirmed = false
    /// The system prompt is up (or the confirmation shows): the page takes no second ask.
    @State private var asking = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// How long "Notifications on" shows before setup moves on.
    static let confirmedHold: Duration = .milliseconds(900)

    var body: some View {
        SetupPage(title: "See what needs you, as it happens",
                  subtitle: "A request to approve, a finished task, a word from Chief. Press and hold one to answer it.") {
            NotificationsShot()
        } content: {
            EmptyView()
        } actions: { actions }
            // Back from a page after this one: the choice can be made again.
            .onDisappear {
                asking = false
                confirmed = false
            }
            #if DEBUG
            .onChange(of: DemoDirector.shared.serial) {
                if DemoDirector.shared.command == .setupNotNow { next() }
            }
            #endif
    }

    @ViewBuilder private var actions: some View {
        ZStack {
            PrimaryCapsule("Turn on notifications", action: ask)
                .accessibilityIdentifier("setup.notifications.allow")
                .opacity(confirmed ? 0 : 1)
                .allowsHitTesting(!asking)
                .accessibilityHidden(confirmed)
            if confirmed {
                OnboardingConfirmed(title: "Notifications on")
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))
                    .accessibilityIdentifier("setup.notifications.confirmed")
            }
        }
        // Kept in place, unseen, once the choice is made: the button above never moves.
        TextCTA("Not now", action: next)
            .accessibilityIdentifier("setup.notifications.not-now")
            .opacity(confirmed ? 0 : 1)
            .disabled(asking)
            .accessibilityHidden(confirmed)
    }

    private func ask() {
        guard !asking else { return }
        asking = true
        Task {
            #if DEBUG
            // `-cmux-mobile-setup-notifications-granted` (captures and UI tests): the person's
            // Allow, without the system prompt, which no test can answer in the app's own process.
            if ProcessInfo.processInfo.arguments.contains("-cmux-mobile-setup-notifications-granted") || OnboardingCapture.held == "notifications-on" {
                await allowed()
                return
            }
            #endif
            let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])) ?? false
            // The token goes to the service once this phone is registered with its team.
            if granted, BuildCapabilities.current.push { UIApplication.shared.registerForRemoteNotifications() }
            if granted { await allowed() } else { next() }
        }
    }

    /// The confirmation, held for `confirmedHold` (its own length, not synchronization), then on.
    private func allowed() async {
        asking = true
        theme.haptics.success()
        withAnimation(reduceMotion ? theme.motion.snap.animation : theme.motion.snappy.animation) { confirmed = true }
        AccessibilityNotification.Announcement(String(localized: "Notifications on")).post()
        #if DEBUG
        // A held moment (captures) stays on the confirmation.
        if OnboardingCapture.held == "notifications-on" { return }
        #endif
        try? await Task.sleep(for: Self.confirmedHold)
        next()
    }
}
#endif
