import AppKit
import CmuxNextCompat
public import Foundation

/// Server-backed feature flags exposed to the immersive onboarding UI (`cmux.onboarding.state`).
public nonisolated struct OnboardingFeatureFlags: Equatable, Sendable, Encodable {
    /// Shows the Pricing Wall after Make cmux yours.
    public var pricingWall: Bool
    /// Shows the iOS QR screen (App Store) after Computer Use.
    public var mobileQR: Bool
    /// Server-configurable iOS App Store download link encoded in the Mobile QR screen.
    public var mobileQRURL: String

    public init(pricingWall: Bool = false, mobileQR: Bool = true, mobileQRURL: String? = nil) {
        self.pricingWall = pricingWall
        self.mobileQR = mobileQR
        self.mobileQRURL = ImmersiveOnboardingQRCode.validatedURL(mobileQRURL)
    }
}

public extension ImmersiveStage {
    /// Canonical presentation order across both base and feature-flagged stages.
    static let presentationOrder: [ImmersiveStage] = [
        .splash,
        .tour,
        .agents,
        .permissions,
        .mobileQR,
        .importData,
        .personalize,
        .pricingWall,
        .welcomeCard,
    ]

    /// Closed-schema analytics identifier for PostHog/Axiom onboarding funnel correlation.
    var analyticsName: String {
        switch self {
        case .splash: "splash"
        case .tour: "tour"
        case .agents: "agents"
        case .permissions: "permissions"
        case .mobileQR: "mobile_qr"
        case .importData: "import_data"
        case .personalize: "personalize"
        case .pricingWall: "pricing_wall"
        case .welcomeCard: "welcome_card"
        }
    }

    init?(name: String) {
        switch name.lowercased() {
        case "splash", "welcome", "0": self = .splash
        case "tour", "1": self = .tour
        case "agents", "2": self = .agents
        case "permissions", "computeruse", "computer_use", "3": self = .permissions
        case "import", "importdata", "import_data", "browser", "browsers", "history", "4": self = .importData
        case "personalize", "makeityours", "make_it_yours", "look", "5": self = .personalize
        case "card", "welcomecard", "welcome_card", "finale", "6": self = .welcomeCard
        case "mobileqr", "mobile_qr", "qr", "ios", "iphone", "appstore", "testflight", "7": self = .mobileQR
        case "pricing", "pricingwall", "pricing_wall", "plans", "8": self = .pricingWall
        default: return nil
        }
    }
}

/// Closed-schema onboarding funnel event helpers kept outside `ImmersiveOnboardingState` to stay well under type-size caps.
@MainActor
enum OnboardingAnalytics {
    static func stageProps(stage: ImmersiveStage, activeCount: Int) -> [String: String] {
        ["stage": stage.analyticsName, "active_stage_count": String(activeCount)]
    }

    static func ctaProps(stage: ImmersiveStage, action: String, plan: String? = nil, activeCount: Int? = nil) -> [String: String] {
        var props = ["stage": stage.analyticsName, "action": action]
        if let plan { props["plan"] = plan }
        if let activeCount { props["active_stage_count"] = String(activeCount) }
        return props
    }

    static func finishProps(stage: ImmersiveStage, completed: Bool, activeCount: Int) -> [String: String] {
        ["stage": stage.analyticsName, "completed": completed ? "true" : "false", "active_stage_count": String(activeCount)]
    }

    static func deduplicatedTracker(_ sink: (@MainActor (String, [String: String]) -> Void)?) -> (@MainActor (String, [String: String]) -> Void)? {
        guard let sink else { return nil }
        var finishedEmitted = false
        return { event, props in
            if event == "onboarding_started" { finishedEmitted = false }
            if event == "onboarding_finished" {
                guard !finishedEmitted else { return }
                finishedEmitted = true
            }
            sink(event, props)
        }
    }
}

public extension ImmersiveOnboardingState {
    static func presentationIndex(of stage: ImmersiveStage) -> Int {
        ImmersiveStage.presentationOrder.firstIndex(of: stage) ?? stage.rawValue
    }

    func isStageEnabled(_ stage: ImmersiveStage) -> Bool {
        switch stage {
        case .agents: false // Configure Your Agents is handled after onboarding
        case .mobileQR: featureFlags.mobileQR
        case .pricingWall: featureFlags.pricingWall
        default: true
        }
    }

    /// Ordered onboarding stages currently enabled by runtime feature flags.
    var activeStages: [ImmersiveStage] { ImmersiveStage.presentationOrder.filter(isStageEnabled) }

    /// Updates runtime feature flags and steps off a gated stage cleanly if it was disabled live.
    func updateFeatureFlags(_ updated: OnboardingFeatureFlags) {
        featureFlags = updated
        guard !isStageEnabled(stage) else { return }
        goTo(stage: nextActiveStage(after: stage) ?? .welcomeCard, playSound: false)
    }

    func nextActiveStage(after current: ImmersiveStage) -> ImmersiveStage? {
        ImmersiveStage.presentationOrder.dropFirst(Self.presentationIndex(of: current) + 1).first(where: isStageEnabled)
    }

    func previousActiveStage(before current: ImmersiveStage) -> ImmersiveStage? {
        ImmersiveStage.presentationOrder.prefix(Self.presentationIndex(of: current)).last(where: isStageEnabled)
    }

    /// Advances unconditionally to the next active stage (used by explicit Continue / Skip buttons).
    /// Records branch-point exposures for both control (`false`) and treatment (`true`) evaluations.
    func goToNextStage() {
        guard classicImport.phase != .importing else { return }
        onTrackAnalyticsEvent?("onboarding_cta_clicked", OnboardingAnalytics.ctaProps(stage: stage, action: "continue", activeCount: activeStages.count))
        recordBranchPointExposure(leaving: stage)
        if let next = nextActiveStage(after: stage) { goTo(stage: next) } else { finish(completed: true) }
    }

    func recordBranchPointExposure(leaving current: ImmersiveStage) {
        switch current {
        case .permissions:
            onRecordFeatureFlagExposure?(.mobileQR)
        case .personalize:
            onRecordFeatureFlagExposure?(.pricingWall)
        default:
            break
        }
    }

    func recordExposureIfGated(_ entered: ImmersiveStage) { if entered == .mobileQR || entered == .pricingWall { onRecordFeatureFlagExposure?(entered) } }

    func recordStageTransition(to entered: ImmersiveStage, isStart: Bool) {
        recordExposureIfGated(entered)
        let props = OnboardingAnalytics.stageProps(stage: entered, activeCount: activeStages.count)
        if isStart { onTrackAnalyticsEvent?("onboarding_started", props) }
        onTrackAnalyticsEvent?("onboarding_stage_viewed", props)
    }

    func recordFinish(completed: Bool) {
        onTrackAnalyticsEvent?("onboarding_finished", OnboardingAnalytics.finishProps(stage: stage, completed: completed, activeCount: activeStages.count))
    }

    /// Wires live runtime feature flags, exposure reporting, analytics funnel events, billing checkout, and account sign-in hooks.
    @discardableResult
    func bindRuntimeFeatureFlags(
        read: @escaping @MainActor () -> OnboardingFeatureFlags, isSignedIn: @escaping @MainActor () -> Bool,
        refresh: @escaping @MainActor () -> Void, observe: (@escaping @MainActor () -> Void) -> (@MainActor () -> Void),
        recordExposure: @escaping @MainActor (ImmersiveStage) -> Void,
        openBilling: @escaping @MainActor (String?, @escaping @MainActor (URL) -> Void) async -> Void,
        signIn: @escaping @MainActor () async -> Void, trackEvent: (@MainActor (String, [String: String]) -> Void)? = nil,
        openCheckoutURL: (@MainActor (URL) -> Void)? = nil
    ) -> @MainActor () -> Void {
        let sync: @MainActor () -> Void = { [weak self] in guard let self else { return }; self.isSignedInToCmux = isSignedIn(); self.updateFeatureFlags(read()) }
        onRefreshFeatureFlags = { [weak self] in self?.isSignedInToCmux = isSignedIn(); refresh() }
        onRecordFeatureFlagExposure = recordExposure
        onTrackAnalyticsEvent = OnboardingAnalytics.deduplicatedTracker(trackEvent)
        // The checkout page opens through the account's services (in front, as every handoff page); the handoff
        // itself begins below, as `.checkout`, before it opens.
        let openCheckout = openCheckoutURL ?? { [weak self] in self?.model.services.openExternal($0) }
        onOpenBilling = { [weak self] plan in
            self?.onTrackAnalyticsEvent?("onboarding_cta_clicked", OnboardingAnalytics.ctaProps(stage: self?.stage ?? .pricingWall, action: "open_billing", plan: plan ?? "default"))
            // task-owner: one checkout start; it can fetch the URL before the browser opens.
            Task {
                await openBilling(plan) { [weak self] url in
                    self?.model.handoff.begin(.checkout)
                    openCheckout(url)
                }
            }
        }
        onSignInToCmux = { [weak self] in
            self?.onTrackAnalyticsEvent?("onboarding_cta_clicked", OnboardingAnalytics.ctaProps(stage: self?.stage ?? .agents, action: "cmux_sign_in"))
            // task-owner: one onboarding sign-in; HostBrowserSignInFlow deduplicates active attempts and reshow on re-click
            Task { [weak self] in
                guard let handoff = self?.model.handoff else { return }
                await handoff.during(.cmuxSignIn, signIn)
                self?.isSignedInToCmux = isSignedIn()
                refresh()
            }
        }
        sync()
        return observe(sync)
    }
}
