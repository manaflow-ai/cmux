public import CmuxNextHomeModel
import Foundation

/// Value snapshot drawn by Meet Chief's onboarding surface (`HomeChiefOnboardingCard`),
/// decoupling the SwiftUI view from live model references.
public struct HomeChiefOnboardingState: Sendable, Equatable {
    /// Current step (single `.meet` step).
    public var step: ChiefOnboardingStep
    /// Resolved startup probe, auto-picked harness/model, and per-harness browsable catalog rows.
    public var engine: HomeChiefOnboardingEngine?
    /// Prompt held while the startup probe finishes; auto-sent as soon as auto-pick resolves.
    public var queuedPrompt: String?
    /// Single-character account monogram for the top-left rail avatar (e.g. "L").
    public var accountInitial: String
    /// Account description shown in the avatar's tooltip (e.g. email or macOS user name).
    public var accountLabel: String
    /// Whether Meet Chief was explicitly reopened from the Command Palette over an existing chat.
    public var reopened: Bool
    /// Whether this process is a DEV/debug build (gates the unobtrusive `Simulate:` menu).
    public var isDevBuild: Bool
    /// Active DEV simulation scenario (`.live` in production and by default in DEV builds).
    public var simulation: HomeChiefOnboardingEngine.SimulationScenario
    /// Whether a settings write failed.
    public var writeFailed: Bool

    public init(step: ChiefOnboardingStep = .meet, engine: HomeChiefOnboardingEngine? = nil,
                queuedPrompt: String? = nil, accountInitial: String = "U", accountLabel: String = "Local account",
                reopened: Bool = false, isDevBuild: Bool = false,
                simulation: HomeChiefOnboardingEngine.SimulationScenario = .live, writeFailed: Bool = false) {
        self.step = step
        self.engine = engine
        self.queuedPrompt = queuedPrompt
        self.accountInitial = accountInitial
        self.accountLabel = accountLabel
        self.reopened = reopened
        self.isDevBuild = isDevBuild
        self.simulation = simulation
        self.writeFailed = writeFailed
    }

    @MainActor
    public init?(_ onboarding: ChiefOnboarding, accountInitial: String = "U", accountLabel: String = "Local account",
                 isDevBuild: Bool = false) {
        guard onboarding.shows else { return nil }
        self.init(step: onboarding.step, accountInitial: accountInitial, accountLabel: accountLabel,
                  reopened: onboarding.reopened, isDevBuild: isDevBuild, writeFailed: onboarding.writeFailed)
    }

    /// True while the initial startup probe has not resolved yet.
    public var isChecking: Bool {
        engine?.isChecking ?? true
    }
}
