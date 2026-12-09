public import CmuxNextHome
import CmuxNextDaemon
public import CmuxNextHomeModel

/// Meet Chief's startup check: which signed-in harness Chief runs on by default, and the DEV simulations of it.
///
/// The order (2026-12-08 brief): Claude Code on Opus 5.5 at high effort; Antigravity on Gemini 4 Neon at medium;
/// Codex on GPT-6.2 Sol at medium (else GPT-6.1 Sol, else its default); none of them signed in: Particle-1, the free
/// hosted model. A model this Mac's catalog lacks falls back to the harness's Default; an effort the model does not
/// take is left out.
extension HomeChiefOnboardingChief {
    /// The default the check picks: a harness, a model (nil: Default) and an effort (nil: the model's own).
    struct Winner: Equatable {
        var harness: String
        var model: String?
        var effort: String?
    }

    /// The preferred models' names, for a model this Mac's catalog does not list (a DEV simulation).
    static let knownTitles: [String: String] = [
        "claude-opus-5-5": "Claude Opus 5.5",
        "gemini-4-neon-medium": "Gemini 4 Neon",
        "gemini-4-neon": "Gemini 4 Neon",
        "gpt-6.2-sol": "GPT-6.2 Sol",
        "gpt-6.1-sol": "GPT-6.1 Sol",
    ]

    /// The harnesses the check tries, best first, each with the models it prefers (first found wins) and its effort.
    static let preferences: [(harness: String, models: [String], effort: String)] = [
        (ChiefBackend.claude.id, ["claude-opus-5-5"], "high"),
        (HomeChiefOnboardingEngine.antigravity, ["gemini-4-neon-medium", "gemini-4-neon"], "medium"),
        (ChiefBackend.codex.id, ["gpt-6.2-sol", "gpt-6.1-sol"], "medium"),
    ]

    /// The sign-ins in a `_acpmux/harness/health` answer (its `harnesses` rows, or the rows themselves), in the
    /// offered order. Ready: installed and not signed out or expired; "unknown" counts as ready, as the check never
    /// opens the Keychain to find out.
    static func accounts(from health: JSONValue) -> [HomeChiefOnboardingEngine.Account] {
        let rows = health["harnesses"]?.arrayValue ?? health.arrayValue ?? []
        return HomeChiefOnboardingEngine.offered.compactMap { harness in
            guard let row = rows.first(where: { $0["id"]?.stringValue == harness.id }) else { return nil }
            let installed = row["path"]?.stringValue?.isEmpty == false
            let auth = row["auth"]?.stringValue ?? "unknown"
            return HomeChiefOnboardingEngine.Account(id: harness.id, installed: installed,
                                                     ready: installed && auth != "signedOut" && auth != "expired",
                                                     authSource: row["authSource"]?.stringValue, endpoint: row["endpoint"]?.stringValue)
        }
    }

    /// The best signed-in harness in `accounts`, on its preferred model where `catalog` has it. A DEV simulation
    /// (`simulated`) shows the preferred model and effort as they would be on a Mac that has them.
    static func winner(_ accounts: [HomeChiefOnboardingEngine.Account], catalog: JSONValue?, shown: HomeChiefSnapshot?,
                       simulated: Bool = false) -> Winner {
        for preference in preferences where accounts.contains(where: { $0.id == preference.harness && $0.ready }) {
            if simulated { return Winner(harness: preference.harness, model: preference.models.first, effort: preference.effort) }
            let ids = catalogModels(preference.harness, catalog: catalog).map(\.id)
            let model = preference.models.lazy.compactMap { want in ids.first { $0 == want } ?? ids.first { $0.hasPrefix(want) } }.first
            let takes = efforts(of: model, harness: preference.harness, catalog: catalog, shown: shown)
            // A model that lists no levels (Gemini 4 Neon Medium carries its own) still gets the preferred one, so the
            // pill says Medium and never falls to a harness's lower default; a model with levels gets it only if listed.
            let effort = takes.contains(preference.effort) || takes.isEmpty ? preference.effort : nil
            return Winner(harness: preference.harness, model: model, effort: effort)
        }
        return Winner(harness: HomeChiefOnboardingEngine.particle, model: nil, effort: nil)
    }

    /// Switches to `winner`: shown at once, written behind it in one set (nothing written while it already runs).
    func pick(_ winner: Winner) {
        let running = shown.flatMap { HomeChiefOnboardingEngine.card(for: $0.harness ?? $0.effective?.harness ?? ChiefBackend.claude.id) }
        picked = Picks(harness: winner.harness, model: .some(winner.model), effort: winner.effort)
        show()
        if running == winner.harness, shown?.model == winner.model, winner.effort == nil || shown?.effort == winner.effort { return }
        var fields: [String: String?] = running == winner.harness ? [:] : HomeChiefCardRules.harnessPick(winner.harness, shown: shown, local: source.isLocal).fields
        fields.merge(HomeChiefCardRules.modelPick(winner.model, shown: shown)) { $1 }
        if let effort = winner.effort { fields["effort"] = .some(effort) }
        _ = write(fields)
    }

    /// DEV: shows Meet Chief as `simulation` would find this Mac, writing nothing; `.live` brings back what this Mac
    /// found and the picks made on it.
    public func simulate(_ simulation: HomeChiefOnboardingSimulation) {
        guard simulation != self.simulation else { return }
        if self.simulation == .live {
            live = Live(picked: picked, accounts: accounts, detection: detection, detected: detected)
        }
        self.simulation = simulation
        guard simulation != .live else {
            if let live {
                picked = live.picked
                accounts = live.accounts
                detection = live.detection
                detected = live.detected
            }
            live = nil
            simulatedMode = nil
            // The live check ended unseen while a simulation showed (its answer was dropped): check again, so the
            // spinner and any held message do not wait forever.
            if detection == .checking {
                check(autoApply: false)
                return
            }
            return show()
        }
        accounts = Self.simulatedAccounts(simulation)
        detected = nil
        guard simulation != .checking else {
            detection = .checking
            return show()
        }
        detection = .checking
        pick(Self.winner(accounts, catalog: catalog, shown: shown, simulated: true))
        resolve(applied: nil)
    }

    /// The permission mode the DEV simulation shows instead of the real one (never written).
    public func simulateMode(_ mode: ChiefPermissionMode) {
        simulatedMode = mode
    }

    /// Whether a DEV simulation shows (picks are not written).
    public var isSimulating: Bool { simulation != .live }

    /// The sign-ins each simulation pretends this Mac has, with the health check's own wording.
    static func simulatedAccounts(_ simulation: HomeChiefOnboardingSimulation) -> [HomeChiefOnboardingEngine.Account] {
        typealias Account = HomeChiefOnboardingEngine.Account
        let claudeIn = Account(id: ChiefBackend.claude.id, installed: true, ready: true, authSource: "Claude subscription", endpoint: "api.anthropic.com")
        let claudeOut = Account(id: ChiefBackend.claude.id, installed: true, ready: false, authSource: "Not signed in", endpoint: "api.anthropic.com")
        let codexIn = Account(id: ChiefBackend.codex.id, installed: true, ready: true, authSource: "ChatGPT sign-in (~/.codex/auth.json)", endpoint: "chatgpt.com")
        let codexOut = Account(id: ChiefBackend.codex.id, installed: true, ready: false, authSource: "Not signed in", endpoint: "chatgpt.com")
        let agyIn = Account(id: HomeChiefOnboardingEngine.antigravity, installed: true, ready: true, authSource: "Google account (agy)", endpoint: "antigravity.google")
        let agyMissing = Account(id: HomeChiefOnboardingEngine.antigravity, installed: false, ready: false, authSource: nil, endpoint: "antigravity.google")
        let particle = Account(id: HomeChiefOnboardingEngine.particle, installed: true, ready: true, authSource: "cmux account (Free, Non-ZDR)", endpoint: "cmux.com/v1/inference")
        let missing: (String) -> Account = { Account(id: $0, installed: false, ready: false, authSource: nil, endpoint: nil) }
        switch simulation {
        case .live, .checking: return []
        case .claude: return [claudeIn, codexOut, agyMissing, particle]
        case .antigravity: return [claudeOut, codexOut, agyIn, particle]
        case .codex: return [claudeOut, codexIn, agyMissing, particle]
        case .cleanMissing: return [missing(ChiefBackend.claude.id), missing(ChiefBackend.codex.id), agyMissing, particle]
        case .cleanSignedOut:
            let agyOut = Account(id: HomeChiefOnboardingEngine.antigravity, installed: true, ready: false, authSource: "Not signed in (agy acp --login)",
                                 endpoint: "antigravity.google")
            return [claudeOut, codexOut, agyOut, particle]
        }
    }
}
