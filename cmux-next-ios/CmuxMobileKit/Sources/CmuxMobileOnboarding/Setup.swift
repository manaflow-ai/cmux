#if os(iOS)
import CmuxMobileAuth
import CmuxMobileDesign
import CmuxMobileModel
import CmuxSpinner
import CmuxTelemetryUplink
import OSLog
import SwiftUI
import UIKit
import UserNotifications

private let theme = CmuxMobileTheme.standard
private let log = Logger(subsystem: "dev.cmux.mobile", category: "shell")

/// First-run setup after sign-in (SPEC 5.5). Each step is a full page pushed in
/// a `NavigationStack`; progress is implicit.
public struct SetupFlow: View {
    /// A setup step. `createTeam` is pushed from the space choice, never planned.
    /// `intro` (the screenshot strip) opens setup whenever setup has anything else to
    /// ask; the last planned page ends it with the finale, then Home.
    /// `permissions` (T14 prototype) only with `devswitch.onboarding.permissions` on.
    /// `diagnostics`: the optional Share diagnostics choice, only where the person has one and has not made it
    /// (``DiagnosticsSharingMode/offersOnboardingChoice(defaults:environment:)``).
    public enum Step: String, Hashable, Sendable, CaseIterable {
        case intro, team, pairMac, notifications, plan, createTeam, permissions, diagnostics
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
    /// The last page moved on: the finale plays over setup, then `finish` runs.
    @State private var finishing = false

    public init(
        steps: [Step], auth: CmuxMobileAuthModel, store: AppStore,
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
                if let first = steps.first { framed(first) } else { theme.colors.bg.color.ignoresSafeArea() }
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
                framed(step).safeAreaInset(edge: .bottom, spacing: 0) { accountFooter(on: step.rawValue) }
            }
        }
        .tint(theme.colors.label.color)
        .overlay {
            if finishing {
                SetupFinale(done: finish)
                    .transition(.opacity.animation(.easeOut(duration: 0.22)))
            }
        }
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

    #if DEBUG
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
                // A 44 pt target (HIG): the bare text button was 16 pt tall, and the footer's
                // padding around it took no taps. The footer's own padding moves into this frame.
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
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
        .frame(maxWidth: .infinity)
        .background(theme.colors.bg.color.ignoresSafeArea())
    }

    /// A page with setup's progress in the navigation bar's middle.
    /// One view tree whatever the plan says: the plan can change under a page that is up.
    private func framed(_ step: Step) -> some View {
        page(step)
            .toolbar {
                CmuxMobileToolbarItem(placement: .principal, hidden: true) {
                    if let progress = Self.progress(of: step, in: plan ?? steps) {
                        SetupProgressBar(count: progress.count, index: progress.index)
                    }
                }
            }
    }

    /// Where `step` stands among the planned pages the progress bar counts (Create your team
    /// counts as the space choice it was pushed from). Nil for a page the plan does not count.
    nonisolated static func progress(of step: Step, in steps: [Step]) -> (index: Int, count: Int)? {
        let counted = steps.filter { $0 != .createTeam }
        let shown = step == .createTeam ? .team : step
        guard let index = counted.firstIndex(of: shown) else { return nil }
        return (index, counted.count)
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
        case .diagnostics: DiagnosticsStep(next: { advance(from: .diagnostics) })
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
        let steps = plan ?? self.steps
        var next = Self.step(after: step, in: steps)
        // A choice stored since the plan was fixed is not asked about again.
        if next == .diagnostics, TelemetryPreference.userChoice() != nil { next = Self.step(after: .diagnostics, in: steps) }
        if next == .plan, planPage?.skips() ?? true { next = Self.step(after: .plan, in: steps) }
        let said = "setup: after \(step), \(next.map { "\($0)" } ?? "done") (plan \(steps))"
        log.info("\(said, privacy: .public)")
        guard let next else {
            // Setup's last page: the finale, then Home.
            guard !finishing else { return }
            withAnimation(.easeOut(duration: 0.22)) { finishing = true }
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
    public nonisolated static let order: [Step] = [.intro, .team, .createTeam, .pairMac, .permissions, .notifications, .diagnostics, .plan]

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
    /// returning account still sees no setup. `offersDiagnostics`: the optional
    /// Share diagnostics page (``DiagnosticsSharingMode/offersOnboardingChoice(defaults:environment:)``),
    /// after the other questions and before the plans page; never on its own, so
    /// an install that already finished setup (an upgrade) is never asked.
    public nonisolated static func plan(teamCount: Int, macReady: Bool, asksNotifications: Bool, sellsPlans: Bool = false,
                                        permissions: PermissionsOnboardingVariant? = nil, offersDiagnostics: Bool = false) -> [Step] {
        var core: [Step] = []
        if teamCount != 1 { core.append(.team) }
        if !macReady { core.append(.pairMac) }
        if asksNotifications { core.append(.notifications) }
        guard !core.isEmpty else { return [] }
        if let permissions {
            if permissions.asksForNotifications { core.removeAll { $0 == .notifications } }
            core.insert(.permissions, at: core.firstIndex(of: .notifications) ?? core.endIndex)
        }
        return [.intro] + core + (offersDiagnostics ? [.diagnostics] : []) + (sellsPlans ? [.plan] : [])
    }

    /// DEBUG captures of one page (`-cmux-mobile-setup-step NAME`): every page in setup's order, so Back walks
    /// them all. The plans page only for a build that sells plans, the permissions page only with its switch on
    /// (or when the capture asks for it by name), the diagnostics page only where it is offered (or asked for by
    /// name), as in a real plan.
    public nonisolated static func captureSteps(sellsPlans: Bool, permissions: Bool, diagnostics: Bool = false) -> [Step] {
        order.filter { $0 != .createTeam && ($0 != .plan || sellsPlans) && ($0 != .permissions || permissions)
            && ($0 != .diagnostics || diagnostics) }
    }

    /// The stack that shows `step` with the planned pages before it under it
    /// (the root is `steps.first`, so it is not on the path).
    public nonisolated static func path(to step: Step, in steps: [Step]) -> [Step] {
        guard let index = steps.firstIndex(of: step), index > 0 else { return [] }
        return Array(steps[1...index])
    }
}

/// Keep short pages centered. Allow more room for the same instructions at
/// accessibility sizes without imposing a minimum width in a narrow window.
@MainActor private func setupColumnWidth(_ size: DynamicTypeSize) -> CGFloat? {
    guard CmuxMobileDevice.isPad else { return nil }
    return size.isAccessibilitySize ? 620 : 480
}

/// A setup page (design spec, section 8): a 40 pt symbol or the welcome's art,
/// a `title` semibold title, the content, then the actions 24 pt above the
/// account footer. The art, the title and the content rise in, in that order
/// (`onboardingRise`); the actions are there from the first frame.
struct SetupPage<Header: View, Content: View, Actions: View>: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let title: Text
    @ViewBuilder let header: () -> Header
    @ViewBuilder let content: () -> Content
    @ViewBuilder let actions: () -> Actions

    init(title: LocalizedStringKey, @ViewBuilder header: @escaping () -> Header, @ViewBuilder content: @escaping () -> Content,
         @ViewBuilder actions: @escaping () -> Actions) {
        self.init(titleText: Text(title), header: header, content: content, actions: actions)
    }

    /// A title already localized (a module catalog's string, `bundle: .module`).
    init(titleText: Text, @ViewBuilder header: @escaping () -> Header, @ViewBuilder content: @escaping () -> Content,
         @ViewBuilder actions: @escaping () -> Actions) {
        self.title = titleText
        self.header = header
        self.content = content
        self.actions = actions
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header().frame(maxWidth: .infinity)
                        .onboardingRise(0)
                    title
                        .font(theme.type.welcomeTitle)
                        .foregroundStyle(theme.colors.label)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        // A measure that breaks a two-line title evenly, not one word on its own line.
                        .frame(maxWidth: 320)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 24)
                        .accessibilityAddTraits(.isHeader)
                        .onboardingRise(1)
                    content()
                        .frame(maxWidth: .infinity)
                        .padding(.top, 14)
                        .onboardingRise(2)
                }
                .padding(.top, 24)
            }
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.center, for: .alignment)
            VStack(spacing: 10) { actions() }
                .padding(.top, 12)
                .padding(.bottom, 24)
        }
        .padding(.horizontal, theme.metrics.sideMargin)
        // Keep the footer buttons with the setup text, even in a full-screen iPad window.
        .frame(maxWidth: setupColumnWidth(typeSize))
        .background(theme.colors.bg.color.ignoresSafeArea())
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
    @Environment(\.dynamicTypeSize) private var typeSize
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
                VStack(alignment: .leading, spacing: 6) {
                    Text("Choose a space")
                        .font(theme.type.welcomeTitle)
                        .foregroundStyle(theme.colors.label)
                        .accessibilityAddTraits(.isHeader)
                        .onboardingRise(0)
                    Text("Your Macs appear in their signed-in space.")
                        .font(theme.type.rowSubtitle)
                        .foregroundStyle(theme.colors.label2)
                        .fixedSize(horizontal: false, vertical: true)
                        .onboardingRise(1)
                }
                .padding(.horizontal, theme.metrics.sideMargin)
                .padding(.top, 12)
                .padding(.bottom, 16)
                VStack(spacing: 0) {
                    row(action: pickPersonal) { personalRow }
                        .accessibilityIdentifier("setup.teams.personal")
                        .onboardingRise(2)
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
                    .onboardingRise(3)
                }
                .animation(theme.motion.smooth.animation.unlessReduceMotion, value: phase)
            }
            .frame(maxWidth: setupColumnWidth(typeSize))
        }
        .defaultScrollAnchor(CmuxMobileDevice.isPad ? .center : nil, for: .alignment)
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
/// is ready to use when setup ends. Its picture, a field of terminal cells,
/// scans once every 2.4 s while it waits, and lights the cmux prompt when a
/// Mac allows the phone.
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
        SetupPage(title: "Connect your Mac") {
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
            try? await Task.sleep(for: .seconds(ConnectMacArt.readyDuration + 0.1))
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

    /// The field of cells (`ConnectMacArt`): a scan every 2.4 s while waiting (Reduce Motion:
    /// still), then the prompt lighting when a Mac allows the phone; settled when one already had.
    private func art(ready: Bool) -> some View {
        let settled = foundAtStart || (reduceMotion && ready)
        let waiting = !settled && foundAt == nil && !reduceMotion
        // Frames only while something moves: every display frame during the ready moment, the
        // 1.5 s scan of each 2.4 s wait cycle (none in the 0.9 s gap), one frame when settled
        // (S6, `ConnectMacArtSchedule`).
        let schedule = ConnectMacArtSchedule(mode: riding ? .riding
            : waiting ? .pulses(since: waitingSince, period: ConnectMacArt.waitPeriod, active: ConnectMacArt.pulseDuration)
            : .still)
        return TimelineView(schedule) { context in
            let moment: Double? = settled ? .infinity : foundAt.map { context.date.timeIntervalSince($0) }
            let pulse: Double? = {
                guard waiting else { return nil }
                let u = context.date.timeIntervalSince(waitingSince).truncatingRemainder(dividingBy: ConnectMacArt.waitPeriod)
                return u < ConnectMacArt.pulseDuration ? u : nil
            }()
            ConnectMacArt(pulse: pulse, ready: moment, still: reduceMotion)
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
private struct NotificationsStep: View {
    let next: () -> Void
    /// The person allowed notifications: the button says so for a moment, then setup moves on.
    @State private var granted = false
    @State private var asking = false

    var body: some View {
        SetupPage(title: "See what needs you, as it happens") {
            NotificationsShot()
        } content: {
            Text("A request to approve, a finished task, a word from Chief. Press and hold one to answer it without opening cmux.")
                .font(theme.type.rowSubtitle)
                .foregroundStyle(theme.colors.label2)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 340)
        } actions: { actions }
            #if DEBUG
            .onChange(of: DemoDirector.shared.serial) { if DemoDirector.shared.command == .setupNotNow { next() } }
            #endif
    }

    @ViewBuilder private var actions: some View {
        ZStack {
            PrimaryCapsule("Turn on notifications", action: ask)
                .opacity(granted ? 0 : 1)
                .allowsHitTesting(!granted && !asking)
                .accessibilityIdentifier("setup.notifications.allow")
            if granted {
                Label("Notifications on", systemImage: "checkmark")
                    .font(theme.type.cta)
                    .foregroundStyle(theme.colors.success)
                    .frame(maxWidth: .infinity, minHeight: CmuxMobileCapsuleSize.large.height)
                    .background(theme.colors.success.color.opacity(0.14), in: Capsule())
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    .accessibilityIdentifier("setup.notifications.on")
            }
        }
        .animation(theme.motion.snappy.animation.unlessReduceMotion, value: granted)
        TextCTA("Not now", action: next)
            .opacity(granted ? 0 : 1)
            .allowsHitTesting(!granted)
            .accessibilityIdentifier("setup.notifications.not-now")
    }

    /// The system's prompt; allowed, a beat of "Notifications on" before the next page
    /// (a bounded hold for the person to see their answer took, not synchronization).
    private func ask() {
        guard !asking else { return }
        asking = true
        Task {
            let allowed = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])) ?? false
            // The token goes to the service once this phone is registered with its team.
            if allowed, BuildCapabilities.current.push { UIApplication.shared.registerForRemoteNotifications() }
            if allowed {
                granted = true
                theme.haptics.success()
                try? await Task.sleep(for: .seconds(0.8))
            }
            asking = false
            next()
        }
    }
}
#endif
