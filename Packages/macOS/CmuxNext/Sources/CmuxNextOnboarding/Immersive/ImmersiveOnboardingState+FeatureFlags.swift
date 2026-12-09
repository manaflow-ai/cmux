public import Foundation

/// Server-backed feature flags exposed to the immersive onboarding UI (`cmux.onboarding.state`).
public nonisolated struct OnboardingFeatureFlags: Equatable, Sendable, Encodable {
    /// Shows the Pricing Wall after Make cmux yours.
    public var pricingWall: Bool
    /// Shows the iOS QR screen (TestFlight) after Computer Use.
    public var mobileQR: Bool
    /// Shows the cmux Cloud onboarding flow.
    public var cloud: Bool

    public init(pricingWall: Bool = false, mobileQR: Bool = false, cloud: Bool = false) {
        self.pricingWall = pricingWall
        self.mobileQR = mobileQR
        self.cloud = cloud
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
        .cloud,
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
        case .cloud: "cloud"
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
        case "mobileqr", "mobile_qr", "qr", "ios", "iphone", "testflight", "7": self = .mobileQR
        case "pricing", "pricingwall", "pricing_wall", "plans", "8": self = .pricingWall
        case "cloud", "9": self = .cloud
        default: return nil
        }
    }
}

public extension ImmersiveOnboardingState {
    static func presentationIndex(of stage: ImmersiveStage) -> Int {
        ImmersiveStage.presentationOrder.firstIndex(of: stage) ?? stage.rawValue
    }

    func isStageEnabled(_ stage: ImmersiveStage) -> Bool {
        switch stage {
        case .mobileQR: featureFlags.mobileQR
        case .pricingWall: featureFlags.pricingWall
        case .cloud: featureFlags.cloud
        default: true
        }
    }

    /// Ordered onboarding stages currently enabled by runtime feature flags.
    var activeStages: [ImmersiveStage] {
        ImmersiveStage.presentationOrder.filter(isStageEnabled)
    }

    /// Updates runtime feature flags and steps off a gated stage cleanly if it was disabled live.
    func updateFeatureFlags(_ updated: OnboardingFeatureFlags) {
        featureFlags = updated
        guard !isStageEnabled(stage) else { return }
        if let fallback = nextActiveStage(after: stage) {
            goTo(stage: fallback, playSound: false)
        } else {
            goTo(stage: .welcomeCard, playSound: false)
        }
    }

    func nextActiveStage(after current: ImmersiveStage) -> ImmersiveStage? {
        let idx = Self.presentationIndex(of: current)
        return ImmersiveStage.presentationOrder.dropFirst(idx + 1).first(where: isStageEnabled)
    }

    func previousActiveStage(before current: ImmersiveStage) -> ImmersiveStage? {
        let idx = Self.presentationIndex(of: current)
        return ImmersiveStage.presentationOrder.prefix(idx).last(where: isStageEnabled)
    }

    /// Advances unconditionally to the next active stage (used by explicit Continue / Skip buttons).
    /// Records branch-point exposures for both control (`false`) and treatment (`true`) evaluations.
    func goToNextStage() {
        onTrackAnalyticsEvent?("onboarding_cta_clicked", [
            "stage": stage.analyticsName,
            "action": "continue",
            "active_stage_count": String(activeStages.count),
        ])
        recordBranchPointExposure(leaving: stage)
        if let next = nextActiveStage(after: stage) {
            goTo(stage: next)
        } else {
            finish(completed: true)
        }
    }

    func recordBranchPointExposure(leaving current: ImmersiveStage) {
        switch current {
        case .permissions:
            onRecordFeatureFlagExposure?(.mobileQR)
        case .personalize:
            onRecordFeatureFlagExposure?(.pricingWall)
            onRecordFeatureFlagExposure?(.cloud)
        default:
            break
        }
    }

    func recordExposureIfGated(_ entered: ImmersiveStage) {
        if entered == .mobileQR || entered == .pricingWall || entered == .cloud {
            onRecordFeatureFlagExposure?(entered)
        }
    }

    func recordStageTransition(to entered: ImmersiveStage, isStart: Bool) {
        recordExposureIfGated(entered)
        let props = [
            "stage": entered.analyticsName,
            "active_stage_count": String(activeStages.count),
        ]
        if isStart {
            onTrackAnalyticsEvent?("onboarding_started", props)
        }
        onTrackAnalyticsEvent?("onboarding_stage_viewed", props)
    }

    func recordFinish(completed: Bool) {
        onTrackAnalyticsEvent?("onboarding_finished", [
            "stage": stage.analyticsName,
            "completed": completed ? "true" : "false",
            "active_stage_count": String(activeStages.count),
        ])
    }

    /// Wires live runtime feature flags, exposure reporting, analytics funnel events, billing checkout, and Cloud sign-in hooks.
    @discardableResult
    func bindRuntimeFeatureFlags(
        read: @escaping @MainActor () -> OnboardingFeatureFlags,
        isSignedIn: @escaping @MainActor () -> Bool,
        refresh: @escaping @MainActor () -> Void,
        observe: (@escaping @MainActor () -> Void) -> (@MainActor () -> Void),
        recordExposure: @escaping @MainActor (ImmersiveStage) -> Void,
        openBilling: @escaping @MainActor (String?) -> Void,
        signIn: @escaping @MainActor () async -> Void,
        trackEvent: (@MainActor (String, [String: String]) -> Void)? = nil
    ) -> @MainActor () -> Void {
        let sync: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.isSignedInToCmux = isSignedIn()
            self.updateFeatureFlags(read())
        }
        onRefreshFeatureFlags = { [weak self] in
            self?.isSignedInToCmux = isSignedIn()
            refresh()
        }
        onRecordFeatureFlagExposure = recordExposure
        onTrackAnalyticsEvent = trackEvent
        onOpenBilling = { [weak self] plan in
            self?.onTrackAnalyticsEvent?("onboarding_cta_clicked", [
                "stage": self?.stage.analyticsName ?? "pricing_wall",
                "action": "open_billing",
                "plan": plan ?? "default",
            ])
            openBilling(plan)
        }
        onSignInToCmux = { [weak self] in
            self?.onTrackAnalyticsEvent?("onboarding_cta_clicked", [
                "stage": self?.stage.analyticsName ?? "cloud",
                "action": "cmux_sign_in",
            ])
            // task-owner: one onboarding sign-in; HostBrowserSignInFlow deduplicates active attempts and reshow on re-click
            Task {
                await signIn()
                self?.isSignedInToCmux = isSignedIn()
                refresh()
            }
        }
        sync()
        return observe(sync)
    }
}
