import CmuxNextHomeModel
import Foundation

/// Meet Chief's engine state as resolved by the startup probe and optional 3-column Liquid Glass model picker:
/// canonical priority order, per-harness availability + credential transparency + browsable model/effort catalog,
/// resolved model/effort (never bare "Default"), and zero-agent Particle-1 fallback state.
public struct HomeChiefOnboardingEngine: Sendable, Equatable {
    /// One rule in the canonical startup auto-pick priority waterfall.
    public struct PreferredModelRule: Sendable, Equatable {
        public let harnessID: String
        /// Ordered candidate model IDs to match against the harness's live/cached catalog.
        public let preferredModels: [String]
        /// Preferred effort level when supported by the resolved model.
        public let preferredEffort: String?

        public init(harnessID: String, preferredModels: [String], preferredEffort: String?) {
            self.harnessID = harnessID
            self.preferredModels = preferredModels
            self.preferredEffort = preferredEffort
        }
    }

    /// Availability of a harness on this Mac, derived solely from safe non-interactive health evidence
    /// (zero macOS Keychain prompts, zero synthetic chat turns, zero token spend).
    public enum Availability: String, Sendable, Equatable {
        case checking
        case ready
        case notSignedIn
        case expired
        case notInstalled

        public var isReady: Bool { self == .ready }
        public var needsSignIn: Bool { self == .notSignedIn || self == .expired }
        public var needsInstall: Bool { self == .notInstalled }
    }

    /// Live phase of Meet Chief's startup probe & auto-pick state machine.
    public enum ProbePhase: Sendable, Equatable {
        /// Safe startup health + catalog check is in flight.
        case checking
        /// A harness & model are ready and applied (`autoPicked`: chosen automatically vs customized).
        case ready(autoPicked: Bool)
        /// None of Claude, Antigravity, or Codex are installed & authenticated on this Mac.
        case noAgentsConnected
    }

    /// DEV-only scenario switcher for exercising every onboarding state without touching real config.
    public enum SimulationScenario: String, CaseIterable, Identifiable, Sendable, Equatable {
        case live
        case checking
        case claudeReady
        case antigravityOnly
        case codexOnly
        case cleanMacNothingInstalled
        case cleanMacSignedOut

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .live: "Live (this Mac)"
            case .checking: "Checking…"
            case .claudeReady: "Claude ready"
            case .antigravityOnly: "Antigravity only"
            case .codexOnly: "Codex only"
            case .cleanMacNothingInstalled: "Clean Mac (nothing installed)"
            case .cleanMacSignedOut: "Clean Mac (signed out)"
            }
        }
    }

    /// One selectable model or effort item. Conforms to `Identifiable` for safe SwiftUI `ForEach`.
    public struct Item: Identifiable, Sendable, Equatable {
        public var id: String { value ?? "__default__" }
        public var value: String?
        public var title: String

        public init(value: String?, title: String) {
            self.value = value
            self.title = title
        }
    }

    /// One browsable model entry inside a harness's column in the 3-column Liquid Glass picker,
    /// carrying the exact reasoning/effort levels that model supports.
    public struct ModelOption: Identifiable, Sendable, Equatable {
        public var id: String { value ?? "__default__" }
        public var value: String?
        public var title: String
        public var efforts: [Item]
        public var defaultEffort: String?

        public init(value: String?, title: String, efforts: [Item] = [], defaultEffort: String? = nil) {
            self.value = value
            self.title = title
            self.efforts = efforts
            self.defaultEffort = defaultEffort
        }
    }

    /// One harness entry shown on the left icon rail of the 3-column Liquid Glass picker,
    /// carrying its live status, credential transparency, and browsable models.
    public struct HarnessRow: Identifiable, Sendable, Equatable {
        public var id: String
        public var title: String
        public var availability: Availability
        public var version: String?
        public var authSource: String
        public var endpoint: String
        public var loginCommand: String?
        public var isFreeFallback: Bool
        public var models: [ModelOption]

        public init(id: String, title: String, availability: Availability, version: String? = nil,
                    authSource: String, endpoint: String, loginCommand: String? = nil,
                    isFreeFallback: Bool = false, models: [ModelOption] = []) {
            self.id = id
            self.title = title
            self.availability = availability
            self.version = version
            self.authSource = authSource
            self.endpoint = endpoint
            self.loginCommand = loginCommand
            self.isFreeFallback = isFreeFallback
            self.models = models
        }
    }

    /// Antigravity's acpmux harness id (acpmux `discover`: `agy` on PATH).
    public static let antigravity = "antigravity"
    /// Particle-1's acpmux harness id (`CMUX_MODELS_PROFILE`), offered as the zero-agent fallback.
    public static let particle = "cmux"

    /// Single canonical auto-pick priority order and preferred models:
    /// 1. Claude -> `claude-opus-5-5` (high / default effort)
    /// 2. Antigravity -> `gemini-4-neon-medium` or `gemini-4-neon` with effort `medium`
    /// 3. Codex -> `gpt-6.2-sol` (fallback `gpt-6.1-sol`) with effort `medium`
    public static let autoPickPriority: [PreferredModelRule] = [
        PreferredModelRule(harnessID: ChiefBackend.claude.id, preferredModels: ["claude-opus-5-5"], preferredEffort: "high"),
        PreferredModelRule(harnessID: antigravity, preferredModels: ["gemini-4-neon-medium", "gemini-4-neon"], preferredEffort: "medium"),
        PreferredModelRule(harnessID: ChiefBackend.codex.id, preferredModels: ["gpt-6.2-sol", "gpt-6.1-sol"], preferredEffort: "medium"),
    ]

    /// The three primary harnesses shown in priority order.
    public static let primaryHarnessIDs: [String] = autoPickPriority.map(\.harnessID)

    /// Maps a running harness id (including Claude routes like `claude-sr2`) to its canonical Meet Chief id.
    public static func canonicalID(for running: String) -> String? {
        if primaryHarnessIDs.contains(running) || running == particle { return running }
        if running.hasPrefix(ChiefBackend.claude.id) { return ChiefBackend.claude.id }
        if running.hasPrefix(ChiefBackend.codex.id) { return ChiefBackend.codex.id }
        return nil
    }

    /// Startup probe & selection phase.
    public var phase: ProbePhase
    /// Primary harnesses (`[claude, antigravity, codex]`) in priority order with live status, transparency & models.
    public var harnesses: [HarnessRow]
    /// Particle-1 (`cmux`) zero-setup fallback status & model.
    public var particleFallback: HarnessRow
    /// Currently active harness id (`claude`, `antigravity`, `codex`, or `cmux`), nil while `.checking` or `.noAgentsConnected`.
    public var harness: String?
    /// Available models for the active `harness`.
    public var models: [Item]
    /// Selected model id (nil = harness default).
    public var model: String?
    /// Concrete display name of the resolved model (never bare "Default").
    public var resolvedModelTitle: String
    /// Available effort levels for the active model.
    public var efforts: [Item]
    /// Selected effort level id.
    public var effort: String?
    /// Concrete display name of the selected effort (nil when the model has no separate effort selector).
    public var resolvedEffortTitle: String?
    /// Active harness's credential source (e.g. `Claude subscription (keychain)`).
    public var authSource: String
    /// Active harness's resolved API endpoint (e.g. `api.anthropic.com`).
    public var endpoint: String
    /// Whether a manual refresh is currently running.
    public var isRefreshing: Bool

    public init(phase: ProbePhase, harnesses: [HarnessRow], particleFallback: HarnessRow, harness: String?,
                models: [Item], model: String?, resolvedModelTitle: String, efforts: [Item], effort: String?,
                resolvedEffortTitle: String? = nil, authSource: String, endpoint: String, isRefreshing: Bool = false) {
        self.phase = phase
        self.harnesses = harnesses
        self.particleFallback = particleFallback
        self.harness = harness
        self.models = models
        self.model = model
        self.resolvedModelTitle = resolvedModelTitle
        self.efforts = efforts
        self.effort = effort
        self.resolvedEffortTitle = resolvedEffortTitle
        self.authSource = authSource
        self.endpoint = endpoint
        self.isRefreshing = isRefreshing
    }

    /// True while the initial startup probe is still running.
    public var isChecking: Bool { phase == .checking }

    /// True when none of Claude, Antigravity, or Codex are ready and Particle-1 hasn't been picked yet.
    public var isCleanMacFallback: Bool { phase == .noAgentsConnected }

    /// All harnesses shown on the left icon rail (`[claude, antigravity, codex, cmux]`).
    public var railRows: [HarnessRow] { harnesses + [particleFallback] }

    /// The active `HarnessRow` (either one of the 3 primary harnesses or Particle-1).
    public var activeRow: HarnessRow? {
        guard let harness else { return nil }
        return row(for: harness)
    }

    public func row(for id: String) -> HarnessRow? {
        if id == Self.particle { return particleFallback }
        return harnesses.first { $0.id == id }
    }
}
