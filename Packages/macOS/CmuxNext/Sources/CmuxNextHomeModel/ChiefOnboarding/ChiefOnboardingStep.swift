/// One screen of Meet Chief (``ChiefOnboarding``), simplest first: who Chief is and what it does, then the harness
/// and model its turns run on, then its name, photo and permissions (progressive complexity, David Beyer
/// 2026-11-20). The raw values are the onboarding rules' step names (cmux-home-rules `welcome/onboarding.rs`), kept
/// while the app links a rules library that names the second and third steps `access` and `look`.
public enum ChiefOnboardingStep: String, CaseIterable, Codable, Hashable, Sendable {
    /// Who Chief is, and what it does for the person: agents, memory, follow-ups.
    case meet
    /// The harness, model and effort of Chief's turns (`chief.engine.set`), and `chief.autoRouteSubagents`.
    case harness = "access"
    /// Chief's name and photo, and what it may do on this Mac (`chief.permissionMode`).
    case customize = "look"
}
