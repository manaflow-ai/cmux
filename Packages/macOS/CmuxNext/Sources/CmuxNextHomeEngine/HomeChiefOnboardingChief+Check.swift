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

    /// `harness`'s models in the catalog (`_acpmux/models` `harnesses[].models`), in the catalog's top order first,
    /// without the ones this account cannot run.
    static func catalogModels(_ harness: String, catalog: JSONValue?) -> [ChiefEngineReport.Model] {
        guard let entries = catalog?["harnesses"]?.arrayValue,
              let entry = entries.first(where: { $0["harness"]?.stringValue == harness }),
              let rows = entry["models"]?.arrayValue else { return [] }
        let decoder = JSONDecoder()
        let models = rows.compactMap { row -> ChiefEngineReport.Model? in
            guard row["unavailable"] == nil, let id = row["id"]?.stringValue, id != "default" else { return nil }
            if let data = try? JSONEncoder().encode(row), let model = try? decoder.decode(ChiefEngineReport.Model.self, from: data) {
                return model
            }
            return ChiefEngineReport.Model(id: id, name: row["name"]?.stringValue ?? id)
        }
        let top = entry["topModels"]?.arrayValue?.compactMap(\.stringValue) ?? []
        guard !top.isEmpty else { return models }
        let rank = Dictionary(top.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return models.sorted { (rank[$0.id] ?? Int.max) < (rank[$1.id] ?? Int.max) }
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
        let efforts = levels.map { HomeChiefOnboardingEngine.Item(value: $0, title: effortName($0)) }
        let effort = picks.effort.flatMap { levels.contains($0) ? $0 : nil } ?? picked?.defaultEffort.flatMap { levels.contains($0) ? $0 : nil }
        return HomeChiefOnboardingEngine(harnesses: harnesses, harness: harness, models: items(harness), model: model,
                                         modelTitle: picked.map { $0.shortName ?? $0.name } ?? model ?? HomeEngineStrings.defaultValue,
                                         efforts: efforts, effort: effort,
                                         groups: harnesses.map { .init(id: $0.id, title: $0.title, models: items($0.id)) })
    }

    /// An effort level's name where no rules answer names it (the catalog alone).
    static func effortName(_ level: String) -> String {
        switch level {
        case "xhigh": "Extra high"
        default: level.prefix(1).uppercased() + level.dropFirst()
        }
    }
}
