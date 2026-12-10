import CmuxNextDaemon
import CmuxNextHome
import CmuxNextHomeModel

/// One of the DEV bar's startup states (``HomeChiefOnboardingSimulation``), as Meet Chief would show it on a Mac
/// in that state: what the check found, and the engine under the picks made in the preview. It reads nothing from
/// the brain and writes nothing to it. A harness this Mac's catalog lacks gets stand-in models, so every state can
/// be judged on any Mac.
struct HomeChiefOnboardingPreview {
    let simulation: HomeChiefOnboardingSimulation

    init(_ simulation: HomeChiefOnboardingSimulation) {
        self.simulation = simulation
    }

    private typealias Connection = HomeChiefOnboardingSetup.Connection

    private static let claude = ChiefBackend.claude.id
    private static let codex = ChiefBackend.codex.id
    private static let antigravity = HomeChiefOnboardingEngine.antigravity
    private static let particle = HomeChiefOnboardingEngine.particle

    /// The stand-in models, by harness.
    private static let models: [String: [ChiefEngineReport.Model]] = [
        claude: [model("claude-opus-5-5", "Claude Opus 5.5", high: true), model("claude-sonnet-5-5", "Claude Sonnet 5.5", high: true),
                 model("claude-haiku-5-5", "Claude Haiku 5.5")],
        antigravity: [model("gemini-4-neon", "Gemini 4 Neon"), model("gemini-4-flash", "Gemini 4 Flash")],
        codex: [model("gpt-6.2-sol", "GPT-6.2 Sol"), model("gpt-6.1-sol", "GPT-6.1 Sol")],
        particle: [model("particle-1", "Particle-1", efforts: [])],
    ]

    private static func model(_ id: String, _ name: String, efforts: [String] = ["low", "medium", "high"], high: Bool = false)
        -> ChiefEngineReport.Model {
        var model = ChiefEngineReport.Model(id: id, name: name)
        model.efforts = efforts
        model.defaultEffort = efforts.isEmpty ? nil : high ? "high" : "medium"
        return model
    }

    private static func ready(_ id: String) -> Connection {
        switch id {
        case claude: Connection(id: id, status: .ready, account: "Claude subscription", endpoint: "api.anthropic.com")
        case antigravity: Connection(id: id, status: .ready, account: "Google account (agy)", endpoint: "antigravity.google")
        case codex: Connection(id: id, status: .ready, account: "ChatGPT sign-in (~/.codex/auth.json)", endpoint: "chatgpt.com")
        default: Connection(id: id, status: .ready, account: "cmux account (Free, Non-ZDR)", endpoint: "cmux.com/v1/inference")
        }
    }

    /// The harness the state runs on before any pick in the preview.
    var harness: String {
        switch simulation {
        case .antigravity: Self.antigravity
        case .codex: Self.codex
        case .live, .checking, .claude, .cleanMissing, .cleanSignedOut: Self.claude
        }
    }

    /// What the check found in this state.
    var setup: HomeChiefOnboardingSetup {
        let particle = Self.ready(Self.particle)
        switch simulation {
        case .live, .checking:
            return HomeChiefOnboardingSetup(phase: .checking, simulated: true)
        case .claude:
            return HomeChiefOnboardingSetup(phase: .ready,
                                            connections: [Self.ready(Self.claude), Self.ready(Self.antigravity), Self.ready(Self.codex), particle],
                                            winner: Self.claude, winnerModel: "Claude Opus 5.5", winnerModelID: "claude-opus-5-5", simulated: true)
        case .antigravity:
            return HomeChiefOnboardingSetup(phase: .ready,
                                            connections: [Connection(id: Self.claude, status: .signedOut), Self.ready(Self.antigravity),
                                                          Connection(id: Self.codex, status: .missing), particle],
                                            winner: Self.antigravity, winnerModel: "Gemini 4 Neon", winnerModelID: "gemini-4-neon", simulated: true)
        case .codex:
            return HomeChiefOnboardingSetup(phase: .ready,
                                            connections: [Connection(id: Self.claude, status: .missing),
                                                          Connection(id: Self.antigravity, status: .missing), Self.ready(Self.codex), particle],
                                            winner: Self.codex, winnerModel: "GPT-6.2 Sol", winnerModelID: "gpt-6.2-sol", simulated: true)
        case .cleanMissing, .cleanSignedOut:
            let status: Connection.Status = simulation == .cleanMissing ? .missing : .signedOut
            return HomeChiefOnboardingSetup(phase: .clean,
                                            connections: [Self.claude, Self.antigravity, Self.codex].map { Connection(id: $0, status: status) } + [particle],
                                            simulated: true)
        }
    }

    /// The engine in this state under `picks` (the preview's own): the state's default model and effort until the
    /// person picks another in the preview.
    @MainActor
    func engine(picks: HomeChiefOnboardingChief.Picks) -> HomeChiefOnboardingEngine {
        var picks = picks
        if picks.harness == nil, picks.model == nil, !simulation.isClean, simulation != .checking {
            // The stand-ins list each harness's preferred model first.
            picks.model = .some(Self.models[harness]?.first?.id)
        }
        // The stand-ins only, never this Mac's catalog: a preview reads the same on every Mac.
        return HomeChiefOnboardingChief.catalogEngine(harness: picks.harness ?? harness, picks: picks, catalog: nil, extra: Self.models)
    }
}
