#if DEBUG || CMUX_BENCH_HOOKS
import CmuxNextHomeEngine
import CmuxNextOnboarding
import CmuxNextSettings

/// `debug.onboarding` (DEBUG builds): thin `CmuxNextApp` bridge into
/// ``OnboardingDebugDriver`` and ``ImmersiveOnboardingDebug``.
@MainActor
enum DebugOnboarding {
    static func run(_ params: [String: JSONValue], services: AppServices) -> JSONValue {
        let onboarding = services.onboarding
        let action = params["action"]?.stringValue ?? "state"
        if action.hasPrefix("meet_chief") { return .object(["meet_chief": .object(onboarding.chief.debugRun(action, step: params["step"]?.stringValue).mapValues { .string($0) })]) }
        if action == "immersive" { return ImmersiveOnboardingDebug.runJSON(params, current: { onboarding.immersiveController }, show: { onboarding.showImmersiveOnboarding(startingAt: $0, beat: $1) }, close: { onboarding.closeImmersiveOnboarding(completed: $0) }) }
        if action == "setup_modal" { onboarding.showSetupModal(); return .object(["shown": .bool(onboarding.setupModalController?.isPresented == true)]) }
        if action == "open" {
            onboarding.show(step: params["step"]?.stringValue.flatMap(OnboardingModel.Step.init(rawValue:)) ?? .importData)
        }
        return OnboardingDebugDriver.run(action: action, params: params, controller: onboarding.controller, defaultApps: onboarding.defaultApps)
    }

    static func state(_ onboarding: OnboardingService) -> JSONValue {
        OnboardingDebugDriver.state(controller: onboarding.controller, defaultApps: onboarding.defaultApps)
    }
}
#endif
