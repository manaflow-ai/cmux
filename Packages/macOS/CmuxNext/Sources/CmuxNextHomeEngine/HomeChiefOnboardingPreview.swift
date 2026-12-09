import CmuxNextDaemon
import CmuxNextHome
import CmuxNextHomeModel
import Foundation

/// One of the DEV bar's startup states (``HomeChiefOnboardingSimulation``), as Meet Chief would show it on a Mac
/// in that state: what the check found, and the engine under the picks made in the preview. It reads nothing from
/// the brain and writes nothing to it. A harness this Mac's catalog lacks gets stand-in models, so every state can
/// be judged on any Mac.
///
/// A failure state (``HomeChiefOnboardingSimulation/isFault``) is not a drawn mock: it is the daemon's two answers
/// with the fault in them (``fault``: health rows and a model catalog in the daemon's own shape and words, or the
/// call's error), run through the check's own rules (``HomeChiefOnboardingChief/setup(_:catalog:running:)``). So the
/// card, its facts and its prompt are what a Mac in that state gets.
struct HomeChiefOnboardingPreview {
    let simulation: HomeChiefOnboardingSimulation
    /// When the preview was picked: its faults are dated then.
    let at: Date

    init(_ simulation: HomeChiefOnboardingSimulation, at: Date = Date()) {
        self.simulation = simulation
        self.at = at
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
        case .antigravity, .oldVersion: Self.antigravity
        case .codex: Self.codex
        default: Self.claude
        }
    }

    // MARK: Faults

    /// One health row as `_acpmux/harness/health` sends it.
    private func row(_ id: String, program: String, path: String?, version: String? = nil, auth: String = "signedIn",
                     authDetail: String? = nil, authSource: String? = nil, endpoint: String? = nil, login: String,
                     update: String? = nil, problem: String? = nil) -> JSONValue {
        var row: [String: JSONValue] = ["id": .string(id), "program": .string(program), "channel": .string("stable"),
                                        "outdated": .bool(false), "auth": .string(auth), "login": .string(login),
                                        "checkedAt": .number((at.timeIntervalSince1970 * 1000).rounded()), "autoUpdate": .bool(false)]
        let optional: [String: String?] = ["path": path, "version": version, "authDetail": authDetail, "authSource": authSource,
                                           "endpoint": endpoint, "update": update, "problem": problem]
        for (key, value) in optional { if let value { row[key] = .string(value) } }
        return .object(row)
    }

    private func missing(_ id: String) -> JSONValue {
        switch id {
        case Self.antigravity: row(id, program: "agy", path: nil, auth: "unknown", login: "agy acp --login", problem: "`agy` is not installed")
        case Self.codex: row(id, program: "codex", path: nil, auth: "unknown", login: "codex login", problem: "`codex` is not installed")
        default: row(id, program: "claude", path: nil, auth: "unknown", login: "claude auth login", problem: "`claude` is not installed")
        }
    }

    /// Claude Code installed, with `auth` as the daemon read it.
    private func claudeRow(auth: String = "signedIn", authDetail: String? = nil) -> JSONValue {
        row(Self.claude, program: "claude", path: "/opt/homebrew/bin/claude", version: "2.1.3", auth: auth, authDetail: authDetail,
            authSource: auth == "signedIn" ? "Claude subscription" : nil, endpoint: "api.anthropic.com", login: "claude auth login",
            update: "claude update")
    }

    /// One entry of `_acpmux/models` `harnesses`.
    private static func entry(_ harness: String, models: [ChiefEngineReport.Model], probeError: String? = nil) -> JSONValue {
        var entry: [String: JSONValue] = ["harness": .string(harness),
                                          "models": .array(models.map { .object(["id": .string($0.id), "name": .string($0.name)]) })]
        if let probeError { entry["probeError"] = .string(probeError) }
        return .object(entry)
    }

    private func claudeFault(_ probeError: String?) -> HomeChiefOnboardingProbe {
        HomeChiefOnboardingProbe(health: .success([claudeRow(), missing(Self.antigravity), missing(Self.codex)]),
                                 catalog: .success(.object(["harnesses": .array([Self.entry(Self.claude, models: [], probeError: probeError)])])))
    }

    /// The daemon's two answers in a failure state, nil for a state that has none.
    var fault: HomeChiefOnboardingProbe? {
        let noCatalog = Result<JSONValue, HomeChiefProbeError>.success(.object(["harnesses": .array([])]))
        switch simulation {
        case .live, .checking, .claude, .antigravity, .codex: return nil
        case .cleanMissing:
            return HomeChiefOnboardingProbe(health: .success([Self.claude, Self.antigravity, Self.codex].map(missing)), catalog: noCatalog)
        case .cleanSignedOut:
            return HomeChiefOnboardingProbe(health: .success([
                claudeRow(auth: "signedOut", authDetail: "Not logged in"),
                row(Self.antigravity, program: "agy", path: "/usr/local/bin/agy", version: "1.6.0", auth: "signedOut",
                    authDetail: "no Google account is signed in", login: "agy acp --login", update: "agy update"),
                row(Self.codex, program: "codex", path: "/opt/homebrew/bin/codex", version: "0.149.0", auth: "signedOut",
                    authDetail: "Not logged in", login: "codex login"),
            ]), catalog: noCatalog)
        case .authExpired:
            return HomeChiefOnboardingProbe(health: .success([
                claudeRow(auth: "expired", authDetail: "OAuth token has expired"), missing(Self.antigravity), missing(Self.codex),
            ]), catalog: noCatalog)
        case .oldVersion:
            let old = row(Self.antigravity, program: "agy", path: "/usr/local/bin/agy", version: "1.4.2", authSource: "Google account (agy)",
                          endpoint: "antigravity.google", login: "agy acp --login", update: "agy update")
            let error = "Antigravity CLI 1.4.2 is too old for cmux: `agy acp` needs 1.5.0 or newer. Update it with `agy update`"
            return HomeChiefOnboardingProbe(health: .success([missing(Self.claude), old, missing(Self.codex)]),
                                            catalog: .success(.object(["harnesses": .array([Self.entry(Self.antigravity, models: [], probeError: error)])])))
        case .daemonRefused:
            return HomeChiefOnboardingProbe(health: .failure(.unreachable("the acpmux socket refused the connection (ECONNREFUSED)")),
                                            catalog: .failure(.unreachable("the acpmux socket refused the connection (ECONNREFUSED)")))
        case .offline:
            return HomeChiefOnboardingProbe(health: .success([
                claudeRow(auth: "unknown", authDetail: "`claude auth status` could not reach its provider: getaddrinfo ENOTFOUND api.anthropic.com"),
                missing(Self.antigravity), missing(Self.codex),
            ]), catalog: noCatalog)
        case .usageLimit: return claudeFault("Claude usage limit reached. Your limit will reset at 3am (America/Los_Angeles).")
        case .rateLimited: return claudeFault("API Error: 429 rate limit exceeded; retry after 34 s")
        case .noModels: return claudeFault(nil)
        case .startTimeout: return claudeFault("the model probe timed out after 60 s")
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
        default:
            // A failure state: the daemon's answers with the fault in them, through the check's own rules.
            guard let fault else { return HomeChiefOnboardingSetup(phase: .checking, simulated: true) }
            var catalog: JSONValue?
            if case .success(let models) = fault.catalog { catalog = models }
            var setup = HomeChiefOnboardingChief.setup(fault, catalog: catalog, running: nil).setup
            // Particle-1 is cmux's own and always ready; the daemon lists it only beside Claude Code.
            if !setup.connections.isEmpty {
                setup.connections.removeAll { $0.id == Self.particle }
                setup.connections.append(particle)
            }
            for index in setup.failures.indices where setup.failures[index].checkedAt != nil { setup.failures[index].checkedAt = at }
            setup.simulated = true
            return setup
        }
    }

    /// The engine in this state under `picks` (the preview's own): the state's default model and effort until the
    /// person picks another in the preview.
    @MainActor
    func engine(picks: HomeChiefOnboardingChief.Picks) -> HomeChiefOnboardingEngine {
        var picks = picks
        if picks.harness == nil, picks.model == nil, simulation != .checking, !simulation.isFault || setup.winner != nil {
            // The stand-ins list each harness's preferred model first.
            picks.model = .some(Self.models[harness]?.first?.id)
        }
        // The stand-ins only, never this Mac's catalog: a preview reads the same on every Mac.
        return HomeChiefOnboardingChief.catalogEngine(harness: picks.harness ?? harness, picks: picks, catalog: nil, extra: Self.models)
    }
}
