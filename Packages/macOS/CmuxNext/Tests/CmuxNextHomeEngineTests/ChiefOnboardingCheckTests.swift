import CmuxNextDaemon
import CmuxNextHome
@testable import CmuxNextHomeEngine
import Foundation
import Testing

/// Meet Chief's startup check, from the daemon's two answers alone (the harness health and the model catalog): which
/// harness Chief runs on by default (Claude, then Antigravity, then Codex), on which model and effort, and what a
/// Mac with none of them gets. No Keychain read and no chat turn is part of it.
@MainActor @Suite struct ChiefOnboardingCheckTests {
    static func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    static func health(_ text: String) throws -> [JSONValue] {
        try JSONDecoder().decode([JSONValue].self, from: Data(text.utf8))
    }

    static let catalog = """
    {"harnesses": [
      {"harness": "claude", "models": [{"id": "claude-sonnet-5-5", "name": "Claude Sonnet 5.5"}, {"id": "claude-opus-5-5", "name": "Claude Opus 5.5"}]},
      {"harness": "antigravity", "models": [{"id": "gemini-4-neon", "name": "Gemini 4 Neon", "efforts": ["low", "medium", "high"]}]},
      {"harness": "codex", "models": [{"id": "gpt-6.1-sol", "name": "GPT-6.1 Sol", "efforts": ["low", "medium", "high"]}]}
    ]}
    """

    /// The health rows say what is installed and signed in, with where the credential comes from and where turns go.
    @Test func theHealthRowsBecomeConnections() throws {
        let rows = try Self.health("""
        [{"id": "claude", "path": "/usr/local/bin/claude", "auth": "signedIn", "authSource": "Claude subscription", "endpoint": "api.anthropic.com"},
         {"id": "codex", "path": "/usr/local/bin/codex", "auth": "signedOut"},
         {"id": "antigravity", "auth": "unknown"},
         {"id": "cmux", "path": "builtin", "auth": "unknown"}]
        """)
        let connections = HomeChiefOnboardingChief.connections(rows)
        #expect(connections.map(\.id) == ["claude", "antigravity", "codex", "cmux"])
        #expect(connections.map(\.status) == [.ready, .missing, .signedOut, .ready])
        #expect(connections[0].account == "Claude subscription" && connections[0].endpoint == "api.anthropic.com")
        // A harness the daemon does not list is not on this Mac.
        #expect(HomeChiefOnboardingChief.connections([]).allSatisfy { $0.status == .missing })
    }

    /// Claude first, on Opus 5.5; then Antigravity on Gemini 4 Neon at medium; then Codex on the newest Sol the
    /// catalog lists, at medium; with none of them ready there is no default.
    @Test func theDefaultFollowsTheChecksOrder() throws {
        let catalog = try Self.json(Self.catalog)
        typealias Connection = HomeChiefOnboardingSetup.Connection
        func winner(_ ready: Set<String>) -> HomeChiefOnboardingChief.Winner? {
            HomeChiefOnboardingChief.winner(["claude", "antigravity", "codex", "cmux"].map {
                Connection(id: $0, status: ready.contains($0) ? .ready : .signedOut)
            }, catalog: catalog)
        }
        #expect(winner(["claude", "antigravity", "codex", "cmux"])
            == .init(harness: "claude", model: "claude-opus-5-5", modelName: "Claude Opus 5.5", effort: nil))
        #expect(winner(["antigravity", "codex"]) == .init(harness: "antigravity", model: "gemini-4-neon", modelName: "Gemini 4 Neon", effort: "medium"))
        #expect(winner(["codex", "cmux"]) == .init(harness: "codex", model: "gpt-6.1-sol", modelName: "GPT-6.1 Sol", effort: "medium"))
        // Particle-1 is never a default: it is offered, not assumed.
        #expect(winner(["cmux"]) == nil)
        // A preferred model the catalog lacks: the harness's own default, with nothing written.
        #expect(HomeChiefOnboardingChief.winner([Connection(id: "claude", status: .ready)], catalog: nil) == .init(harness: "claude"))
    }

    /// The DEV bar's previews stand on stand-in values: each state reads the same on any Mac, and none is this
    /// Mac's own answer.
    @Test func thePreviewsAreStandIns() {
        for simulation in HomeChiefOnboardingSimulation.allCases {
            let preview = HomeChiefOnboardingPreview(simulation)
            #expect(preview.setup.simulated, "\(simulation)")
        }
        // The two clean Macs differ only in what each agent needs: an install, or a sign-in.
        let missing = HomeChiefOnboardingPreview(.cleanMissing).setup, signedOut = HomeChiefOnboardingPreview(.cleanSignedOut).setup
        #expect(missing.phase == .clean && missing.winner == nil && signedOut.phase == .clean && signedOut.winner == nil)
        #expect(["claude", "antigravity", "codex"].allSatisfy { missing.connection($0)?.status == .missing })
        #expect(["claude", "antigravity", "codex"].allSatisfy { signedOut.connection($0)?.status == .signedOut })
        #expect(missing.connection("cmux")?.isReady == true && signedOut.connection("cmux")?.isReady == true)
        #expect(HomeChiefOnboardingPreview(.checking).setup.phase == .checking)
        #expect(HomeChiefOnboardingPreview(.antigravity).setup.winner == "antigravity")
        let codex = HomeChiefOnboardingPreview(.codex).engine(picks: .init())
        #expect(codex.harness == "codex" && codex.model == "gpt-6.2-sol" && codex.effort == "medium")
        #expect(codex.groups.map(\.id) == ["claude", "antigravity", "codex", "cmux"])
        let claude = HomeChiefOnboardingPreview(.claude).engine(picks: .init())
        #expect(claude.model == "claude-opus-5-5" && claude.effort == "high")
    }

    /// Each failure preview is the daemon's two answers with a fault in them, run through the check's own rules: the
    /// class the rules read from the daemon's words, and what the check still offers.
    @Test func eachFaultReadsAsItsFailureClass() {
        func found(_ simulation: HomeChiefOnboardingSimulation) -> (phase: HomeChiefOnboardingSetup.Phase, kinds: [HomeChiefSetupFailure.Kind], winner: String?) {
            let setup = HomeChiefOnboardingPreview(simulation).setup
            return (setup.phase, setup.failures.map(\.kind), setup.winner)
        }
        #expect(found(.cleanMissing) == (.clean, [.notFound], nil))
        #expect(found(.cleanSignedOut) == (.clean, [.signedOut], nil))
        #expect(found(.authExpired) == (.clean, [.expired], nil))
        #expect(found(.oldVersion) == (.ready, [.tooOld], "antigravity"))
        #expect(found(.daemonRefused) == (.failed, [.daemonUnreachable], nil))
        #expect(found(.offline) == (.ready, [.providerUnreachable], "claude"))
        #expect(found(.usageLimit) == (.ready, [.usageLimit], "claude"))
        #expect(found(.rateLimited) == (.ready, [.rateLimited], "claude"))
        #expect(found(.noModels) == (.ready, [.modelsUnavailable], "claude"))
        #expect(found(.startTimeout) == (.ready, [.startTimedOut], "claude"))
        // The one card of a clean Mac names the other agents, and carries the daemon's own words.
        let expired = HomeChiefOnboardingPreview(.authExpired).setup.failures.first
        #expect(expired?.harness == "claude" && expired?.detail == "OAuth token has expired" && expired?.version == "2.1.3")
        #expect(expired?.others == ["Antigravity: not installed", "Codex: not installed"])
        // A daemon without the health call is no failure: Chief says what its brain runs on.
        let old = HomeChiefOnboardingChief.setup(.init(health: .failure(.unsupported), catalog: .failure(.unsupported)), catalog: nil, running: "codex")
        #expect(old.setup.phase == .ready && old.setup.winner == "codex" && old.setup.failures.isEmpty)
        // A healthy Mac has none.
        #expect(HomeChiefOnboardingPreview(.claude).setup.failures.isEmpty)
    }
}
