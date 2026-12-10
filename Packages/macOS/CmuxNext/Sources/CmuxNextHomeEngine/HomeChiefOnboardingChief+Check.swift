import CmuxNextDaemon
import CmuxNextHome
import CmuxNextHomeModel
import Foundation

/// Meet Chief's startup check, as pure functions of the daemon's two answers: the harness health
/// (`_acpmux/harness/health`) and the model catalog (`_acpmux/models`). Neither asks the Keychain nor runs a turn.
extension HomeChiefOnboardingChief {
    /// The harness Chief runs on by default, with the model and effort the check prefers on it.
    struct Winner: Equatable {
        var harness: String
        /// The model to write; nil keeps the harness's own default.
        var model: String?
        /// The model's name as Chief says it; nil: the engine's own title.
        var modelName: String?
        /// The effort to write; nil keeps the model's own.
        var effort: String?
    }

    /// The models the check prefers on each harness, best first; the harnesses in the order it tries them.
    static let preferred: [(harness: String, models: [String], effort: String?)] = [
        (ChiefBackend.claude.id, ["claude-opus-5-5"], nil),
        (HomeChiefOnboardingEngine.antigravity, ["gemini-4-neon-medium", "gemini-4-neon"], "medium"),
        (ChiefBackend.codex.id, ["gpt-6.2-sol", "gpt-6.1-sol"], "medium"),
    ]

    /// What the health rows say about each offered harness. A harness is ready when it is installed and nothing
    /// says it is signed out: a sign-in the check cannot read without the Keychain counts as ready.
    static func connections(_ rows: [JSONValue]) -> [HomeChiefOnboardingSetup.Connection] {
        HomeChiefOnboardingEngine.offered.map { harness in
            guard let row = rows.first(where: { $0["id"]?.stringValue == harness.id }) else {
                return HomeChiefOnboardingSetup.Connection(id: harness.id, status: .missing)
            }
            let status: HomeChiefOnboardingSetup.Connection.Status
            if row["path"]?.stringValue == nil {
                status = .missing
            } else {
                switch row["auth"]?.stringValue {
                case "signedOut": status = .signedOut
                case "expired": status = .expired
                default: status = .ready
                }
            }
            return HomeChiefOnboardingSetup.Connection(id: harness.id, status: status, account: row["authSource"]?.stringValue,
                                                       endpoint: row["endpoint"]?.stringValue)
        }
    }

    /// The first ready harness in the check's order (Claude, Antigravity, Codex), on its preferred model when the
    /// catalog lists it (else the harness's own default); nil on a Mac with none of them ready.
    static func winner(_ connections: [HomeChiefOnboardingSetup.Connection], catalog: JSONValue?) -> Winner? {
        for choice in preferred where connections.first(where: { $0.id == choice.harness })?.isReady == true {
            let models = catalogModels(choice.harness, catalog: catalog)
            guard let model = choice.models.lazy.compactMap({ wanted in models.first { $0.id == wanted } }).first else {
                return Winner(harness: choice.harness)
            }
            // An effort goes with the model only when the catalog says the model takes it.
            let effort = choice.effort.flatMap { level in model.efforts?.contains(level) == true ? level : nil }
            return Winner(harness: choice.harness, model: model.id, modelName: model.name, effort: effort)
        }
        return nil
    }

    /// `harness`'s list rows from the catalog alone: Default, then its models by name.
    static func catalogItems(_ harness: String, catalog: JSONValue?) -> [HomeChiefOnboardingEngine.Item] {
        [HomeChiefOnboardingEngine.Item(value: nil, title: HomeEngineStrings.defaultValue)]
            + catalogModels(harness, catalog: catalog).map { HomeChiefOnboardingEngine.Item(value: $0.id, title: $0.shortName ?? $0.name) }
    }

    /// The engine from the catalog alone, for `harness` under `picks`: what shows before the brain answers, and in
    /// a DEV preview (whose `extra` models stand in for a harness this Mac's catalog lacks).
    static func catalogEngine(harness: String, picks: Picks, catalog: JSONValue?,
                              extra: [String: [ChiefEngineReport.Model]] = [:]) -> HomeChiefOnboardingEngine {
        let harnesses = HomeChiefOnboardingEngine.offered
        func models(_ id: String) -> [ChiefEngineReport.Model] {
            let listed = catalogModels(id, catalog: catalog)
            return listed.isEmpty ? extra[id] ?? [] : listed
        }
        func items(_ id: String) -> [HomeChiefOnboardingEngine.Item] {
            [HomeChiefOnboardingEngine.Item(value: nil, title: HomeEngineStrings.defaultValue)]
                + models(id).map { HomeChiefOnboardingEngine.Item(value: $0.id, title: $0.shortName ?? $0.name) }
        }
        let own = models(harness)
        let model = picks.model ?? nil
        let picked = own.first { $0.id == model }
        let levels = picked?.efforts ?? own.first(where: { $0.efforts?.isEmpty == false })?.efforts ?? []
        let efforts = levels.map { HomeChiefOnboardingEngine.Item(value: $0, title: HomeEngineStrings.effortTitle($0)) }
        let effort = picks.effort.flatMap { levels.contains($0) ? $0 : nil } ?? picked?.defaultEffort.flatMap { levels.contains($0) ? $0 : nil }
        return HomeChiefOnboardingEngine(harnesses: harnesses, harness: harness, models: items(harness), model: model,
                                         modelTitle: picked.map { $0.shortName ?? $0.name } ?? model ?? HomeEngineStrings.defaultValue,
                                         efforts: efforts, effort: effort,
                                         groups: harnesses.map { .init(id: $0.id, title: $0.title, models: items($0.id)) })
    }

    /// The snapshot the titles read for `harness`: the brain's own while it is the harness the brain runs; another
    /// harness's models from the catalog, with nothing it runs yet (each "Default" says only Default).
    static func view(of snapshot: HomeChiefSnapshot, harness: String?, running: String?, model: String?, effort: String?,
                     catalog: JSONValue?) -> HomeChiefSnapshot {
        var view = snapshot
        view.model = model
        view.effort = effort
        guard let harness, harness != running || snapshot.models.isEmpty else { return view }
        let models = catalogModels(harness, catalog: catalog)
        view.harness = harness
        view.models = models
        view.efforts = models.first(where: { $0.efforts?.isEmpty == false })?.efforts ?? []
        view.speeds = []
        view.effective = ChiefEngineReport.Engine(harness: harness)
        return view
    }

    /// The efforts model `value` takes on `harness` (nil value: the harness's default's).
    static func efforts(of value: String?, harness: String?, catalog: JSONValue?, shown: HomeChiefSnapshot?) -> [String] {
        guard let shown else { return [] }
        let running = HomeChiefOnboardingEngine.card(for: shown.harness ?? shown.effective?.harness ?? ChiefBackend.claude.id)
        let titles = HomeChiefEngineTitles(view(of: shown, harness: harness, running: running, model: value, effort: nil, catalog: catalog))
        return titles.namedEfforts.map(\.value)
    }
}
