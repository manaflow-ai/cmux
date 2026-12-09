import Foundation

/// Actions emitted by Meet Chief's inline onboarding surface (`HomeChiefOnboardingCard`)
/// to its host (`ChiefOnboarding+Home`).
public enum HomeChiefOnboardingAction: Sendable, Equatable {
    /// Atomically applies a harness, model, and effort pick from the 3-column Liquid Glass model picker.
    case select(harness: String, model: String?, effort: String?)
    /// The person picked a harness (`claude`, `antigravity`, `codex`, or `cmux` for Particle-1).
    case harness(String)
    /// The person picked a model id (nil selects the harness default).
    case model(String?)
    /// The person picked an effort level id.
    case effort(String)
    /// The person clicked Sign in or Install for an unauthenticated/missing harness (or `cmux` sign-in).
    case signIn(String)
    /// The person clicked "More Settings…" in the floating 3-column model picker to open Settings > Chief.
    case openMoreSettings
    /// DEV-only: switch simulated onboarding scenario without mutating real Chief settings.
    case simulate(HomeChiefOnboardingEngine.SimulationScenario)
    /// Dismisses a palette-reopened Meet Chief view.
    case dismiss
}
