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
    /// Ordered onboarding stages currently enabled by runtime feature flags.
    var activeStages: [ImmersiveStage] {
        var stages: [ImmersiveStage] = [.splash, .tour, .agents, .permissions]
        if featureFlags.mobileQR { stages.append(.mobileQR) }
        stages.append(.importData)
        stages.append(.personalize)
        if featureFlags.pricingWall { stages.append(.pricingWall) }
        if featureFlags.cloud { stages.append(.cloud) }
        stages.append(.welcomeCard)
        return stages
    }

    /// Updates runtime feature flags and steps off a gated stage cleanly if it was disabled live.
    func updateFeatureFlags(_ updated: OnboardingFeatureFlags) {
        let previousOrder = activeStages
        featureFlags = updated
        let nextOrder = activeStages
        guard !nextOrder.contains(stage) else { return }
        if let prevIdx = previousOrder.firstIndex(of: stage),
           let fallback = previousOrder.dropFirst(prevIdx + 1).first(where: { nextOrder.contains($0) }) {
            goTo(stage: fallback, playSound: false)
        } else {
            goTo(stage: .welcomeCard, playSound: false)
        }
    }

    func nextActiveStage(after current: ImmersiveStage) -> ImmersiveStage? {
        let order = activeStages
        guard let idx = order.firstIndex(of: current) else { return nil }
        return idx + 1 < order.count ? order[idx + 1] : nil
    }

    func previousActiveStage(before current: ImmersiveStage) -> ImmersiveStage? {
        let order = activeStages
        guard let idx = order.firstIndex(of: current) else { return nil }
        return idx > 0 ? order[idx - 1] : nil
    }

    /// Advances unconditionally to the next active stage (used by explicit Continue / Skip buttons).
    func goToNextStage() {
        if let next = nextActiveStage(after: stage) {
            goTo(stage: next)
        } else {
            finish(completed: true)
        }
    }

    func recordExposureIfGated(_ entered: ImmersiveStage) {
        if entered == .mobileQR || entered == .pricingWall || entered == .cloud {
            onRecordFeatureFlagExposure?(entered)
        }
    }

    /// Wires live runtime feature flags, exposure reporting, billing checkout, and Cloud sign-in hooks.
    @discardableResult
    func bindRuntimeFeatureFlags(
        read: @escaping @MainActor () -> OnboardingFeatureFlags,
        isSignedIn: @escaping @MainActor () -> Bool,
        refresh: @escaping @MainActor () -> Void,
        observe: (@escaping @MainActor () -> Void) -> (@MainActor () -> Void),
        recordExposure: @escaping @MainActor (ImmersiveStage) -> Void,
        openBilling: @escaping @MainActor (String?) -> Void,
        signIn: @escaping @MainActor () async -> Void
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
        onOpenBilling = openBilling
        onSignInToCmux = { [weak self] in
            // task-owner: one onboarding sign-in; ends when sign-in completes and flags refresh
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
