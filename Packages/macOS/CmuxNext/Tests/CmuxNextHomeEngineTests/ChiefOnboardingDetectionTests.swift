import CmuxNextDaemon
import CmuxNextHome
@testable import CmuxNextHomeEngine
import Foundation
import Testing

/// Meet Chief's startup check (2026-12-08 brief): Claude first, then Antigravity, then Codex, else Particle-1; a
/// sign-in the check cannot see without the Keychain counts as signed in; a model the catalog lacks is Default.
@MainActor @Suite struct ChiefOnboardingDetectionTests {
    static func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    static let catalog = """
    {"harnesses": [
      {"harness": "claude", "models": [{"id": "claude-opus-5-5", "name": "Opus 5.5"}, {"id": "claude-sonnet-5-5", "name": "Sonnet 5.5"}]},
      {"harness": "antigravity", "models": [{"id": "gemini-4-neon-medium", "name": "Gemini 4 Neon"}]},
      {"harness": "codex", "models": [{"id": "gpt-6.1-sol-preview", "name": "GPT-6.1 Sol"}]}
    ]}
    """

    static func health(claude: String?, antigravity: String?, codex: String?) throws -> JSONValue {
        func row(_ id: String, _ auth: String?) -> String {
            guard let auth else { return #"{"id": "\#(id)", "auth": "signedOut"}"# }
            return #"{"id": "\#(id)", "path": "/usr/local/bin/\#(id)", "auth": "\#(auth)", "authSource": "src-\#(id)", "endpoint": "host-\#(id)"}"#
        }
        return try json(#"{"harnesses": [\#(row("claude", claude)), \#(row("antigravity", antigravity)), \#(row("codex", codex))]}"#)
    }

    @Test func healthRowsBecomeAccountsWithNoSecret() throws {
        let accounts = HomeChiefOnboardingChief.accounts(from: try Self.health(claude: "unknown", antigravity: "expired", codex: nil))
        // The picker's order (``HomeChiefOnboardingEngine/offered``), not the waterfall's.
        #expect(accounts.map(\.id) == ["claude", "codex", "antigravity"])
        #expect(accounts.map(\.ready) == [true, false, false], "unknown is ready (no Keychain read); missing and expired are not")
        #expect(accounts.map(\.installed) == [true, false, true])
        #expect(accounts.first?.authSource == "src-claude" && accounts.first?.endpoint == "host-claude")
    }

    @Test func claudeWinsThenAntigravityThenCodexElseParticle() throws {
        let catalog = try Self.json(Self.catalog)
        func winner(_ claude: String?, _ antigravity: String?, _ codex: String?) throws -> HomeChiefOnboardingChief.Winner {
            let accounts = HomeChiefOnboardingChief.accounts(from: try Self.health(claude: claude, antigravity: antigravity, codex: codex))
            return HomeChiefOnboardingChief.winner(accounts, catalog: catalog, shown: nil)
        }
        #expect(try winner("signedIn", "signedIn", "signedIn") == .init(harness: "claude", model: "claude-opus-5-5", effort: "high"))
        #expect(try winner("signedOut", "signedIn", "signedIn") == .init(harness: "antigravity", model: "gemini-4-neon-medium", effort: "medium"))
        // GPT-6.2 Sol is not in the catalog: GPT-6.1 Sol by prefix.
        #expect(try winner(nil, nil, "signedIn") == .init(harness: "codex", model: "gpt-6.1-sol-preview", effort: "medium"))
        #expect(try winner(nil, "expired", "signedOut") == .init(harness: "cmux", model: nil, effort: nil))
    }

    @Test func aModelTheCatalogLacksIsDefault() throws {
        let accounts = HomeChiefOnboardingChief.accounts(from: try Self.health(claude: "signedIn", antigravity: nil, codex: nil))
        #expect(HomeChiefOnboardingChief.winner(accounts, catalog: nil, shown: nil).model == nil)
    }

    /// Each DEV simulation shows the waterfall's own default, also on a Mac whose catalog lacks the model: Antigravity
    /// on Gemini 4 Neon Medium at Medium (never Low), and a clean Mac on Particle-1.
    @Test func eachSimulationShowsTheWaterfallsDefault() {
        func winner(_ simulation: HomeChiefOnboardingSimulation) -> HomeChiefOnboardingChief.Winner {
            HomeChiefOnboardingChief.winner(HomeChiefOnboardingChief.simulatedAccounts(simulation), catalog: nil, shown: nil, simulated: true)
        }
        #expect(winner(.claude) == .init(harness: "claude", model: "claude-opus-5-5", effort: "high"))
        #expect(winner(.antigravity) == .init(harness: "antigravity", model: "gemini-4-neon-medium", effort: "medium"))
        #expect(winner(.codex) == .init(harness: "codex", model: "gpt-6.2-sol", effort: "medium"))
        #expect(winner(.cleanMissing) == .init(harness: "cmux", model: nil, effort: nil))
        #expect(winner(.cleanSignedOut) == .init(harness: "cmux", model: nil, effort: nil))
        #expect(HomeChiefOnboardingChief.simulatedAccounts(.cleanSignedOut).filter { $0.id != "cmux" }.allSatisfy { $0.installed && !$0.ready })
        #expect(HomeChiefOnboardingChief.simulatedAccounts(.cleanMissing).filter { $0.id != "cmux" }.allSatisfy { !$0.installed })
    }

    /// A pick made while the check runs wins: the check applies no default over it (review of cmux#78251).
    @Test func aPickDuringTheCheckWinsOverTheDefault() async throws {
        let defaults = try #require(UserDefaults(suiteName: "ChiefOnboardingDetectionTests.\(UUID().uuidString)"))
        let gate = HealthGate(), health = try Self.health(claude: "signedIn", antigravity: nil, codex: "signedIn")
        let chief = HomeChiefOnboardingChief(source: RecordingChief(), catalog: { try? Self.json(Self.catalog) },
                                             health: { await gate.wait(); return health }, rename: { _ in nil }, defaults: defaults)
        let check = chief.check(autoApply: true)
        chief.pickHarness("codex")
        gate.release()
        await check.value
        #expect(chief.engine?.harness == "codex")
        #expect(!defaults.bool(forKey: HomeChiefOnboardingChief.autoAppliedKey))
    }

    /// Back to live from a DEV simulation started during the check: the check runs again and ends, so a held
    /// message is not stuck behind a spinner that never stops (review of cmux#78251).
    @Test(.timeLimit(.minutes(1))) func leavingASimulationDuringTheCheckChecksAgain() async throws {
        let gate = HealthGate(), health = try Self.health(claude: "signedIn", antigravity: nil, codex: nil)
        let chief = HomeChiefOnboardingChief(source: RecordingChief(), health: { await gate.wait(); return health },
                                             rename: { _ in nil }, defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        chief.check(autoApply: false)
        chief.simulate(.codex)
        chief.simulate(.live)
        #expect(chief.detection == .checking)
        gate.release()
        await chief.untilResolved()
        #expect(chief.detection == .resolved)
        #expect(chief.accounts.contains { $0.id == "claude" && $0.ready })
    }
}

/// Holds the health answer until the test lets it go.
@MainActor private final class HealthGate {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var open = false

    func wait() async {
        guard !open else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        open = true
        let all = waiting
        waiting = []
        for continuation in all { continuation.resume() }
    }
}

/// A Chief on Particle-1 that takes every write.
private final class RecordingChief: HomeChiefEngineSource, @unchecked Sendable {
    var harness = "cmux"
    var isLocal: Bool { true }
    var place: String? { nil }

    func read() async throws(HomeChiefEngineError) -> HomeChiefSnapshot {
        HomeChiefSnapshot(harness: harness, model: nil, effort: nil, avatar: nil, turns: [])
    }

    func set(_ fields: [String: String?]) async throws(HomeChiefEngineError) -> HomeChiefSnapshot {
        if case let value?? = fields["harness"] { harness = value }
        return try await read()
    }
}
