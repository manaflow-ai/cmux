import CmuxNextDaemon
import CmuxNextHomeModel
import CmuxNextPageContract
import Foundation

/// The pickers' items for one snapshot, and the rows that stand for what runs while a field is not
/// chosen: the pickers show "Opus 5.5" and "Medium", never "Default" (Lucas 2026-12-08). The
/// "Default (…)" titles remain for a pinned FFI older than the standing rows.
/// The rules are Rust's `chief_settings.engineTitles` (cmux-home-rules `chief_settings/engine.rs`).
nonisolated struct HomeChiefEngineTitles {
    var harnesses: [(value: String, title: String)]
    /// Every model row's value and title, in the menu's order (``menu`` has its sections).
    var models: [(value: String, title: String)]
    var menu: HomeChiefModelMenu
    /// The efforts the shown model takes (the brain's list when the catalog does not say).
    var efforts: [(value: String, title: String)]
    var defaultHarness: String
    var defaultModel: String
    var defaultEffort: String
    /// The model row that stands for what runs while no model is chosen (the release Default runs,
    /// if known). Nil for an explicit choice or when the harness has not identified the model.
    var standingModel: String?
    /// The effort level that stands for what runs while no effort is chosen. Nil when one is chosen.
    var standingEffort: String?
    /// Whether the Speed row shows: the turns' harness runs a fast tier, and the shown model
    /// does not say it has none (or the Chief is on Fast now, so it can be turned off).
    var offersFast: Bool

    /// - Parameter listed: this Mac's acpmux harness ids, offered after the official engines.
    init(_ snapshot: HomeChiefSnapshot, recents: [String] = [], listed: [String] = []) {
        // A harness can report "default" in place of a release. Let the rules match its
        // resolved release to a menu alias, including on older versions of engineTitles.
        var input = HomeChiefSnapshotWire(snapshot)
        if input.effective?.model == "default" || input.effective?.model == "" { input.effective?.model = nil }
        let reply: Reply? = try? HomeRules.call(
            "chief_settings.engineTitles",
            Request(snapshot: input, recents: recents, listed: listed, strings: HomeChiefRuleStrings()))
        harnesses = reply?.harnesses.map { ($0.value, $0.title) } ?? []
        models = reply?.models.map { ($0.value, $0.title) } ?? []
        menu = HomeChiefModelMenu(entries: reply?.menu.entries.map(\.entry) ?? [])
        efforts = reply?.efforts.map { ($0.value, $0.title) } ?? []
        defaultHarness = reply?.defaultHarness ?? HomeEngineStrings.defaultValue
        defaultModel = reply?.defaultModel ?? HomeEngineStrings.defaultValue
        defaultEffort = reply?.defaultEffort ?? HomeEngineStrings.defaultValue
        standingModel = reply?.standingModel
        standingEffort = reply?.standingEffort
        offersFast = reply?.offersFast ?? false
        if reply != nil, snapshot.model == nil, standingModel == models.first?.value {
            checkFirstRow(input)
        }
    }

    /// Older engineTitles replies select the first row for both an unknown and an unlisted model.
    /// Keep the library's release and alias matching, including context variants.
    private mutating func checkFirstRow(_ snapshot: HomeChiefSnapshotWire) {
        let model = snapshot.effective?.model ?? snapshot.models.first { $0.id == "default" }?.resolvedModel
        guard let id = model, !id.isEmpty, id != "default" else {
            standingModel = nil
            return
        }
        guard id != standingModel else { return }
        if !models.contains(where: { $0.value == id }) {
            guard HomeChiefModelMenu.release(of: id, in: snapshot.models) == nil else { return }
            models.append((id, HomeChiefModelMenu.name(of: id, in: snapshot.models)))
        }
        standingModel = id
    }

    /// Whether `value` is the standing row of `field` ("model", "effort") while `shown` has none chosen.
    func isStanding(_ value: String?, of field: String?, shown: HomeChiefSnapshot) -> Bool {
        guard let value else { return field == "model" && shown.model == nil && standingModel == nil }
        switch field {
        case "model": return shown.model == nil && value == standingModel
        case "effort": return shown.effort == nil && value == standingEffort
        default: return false
        }
    }

    /// `snapshot`, with this Mac's catalog models and efforts for its harness while the brain lists none.
    static func listing(_ snapshot: HomeChiefSnapshot, catalog: CmuxNextDaemon.JSONValue?) -> HomeChiefSnapshot {
        guard snapshot.models.isEmpty, let catalog else { return snapshot }
        let harness = snapshot.harness ?? snapshot.effective?.harness ?? ChiefBackend.claude.id
        let models = HomeChiefOnboardingChief.catalogModels(harness, catalog: catalog, keepDefault: true)
        guard !models.isEmpty else { return snapshot }
        var listed = snapshot
        listed.models = models
        if listed.efforts.isEmpty {
            listed.efforts = models.first(where: { $0.id != "default" && $0.efforts?.isEmpty == false })?.efforts ?? []
        }
        return listed
    }

    /// `value` as the daemon's JSON type: the same cases, so no encode and decode.
    nonisolated static func daemonJSON(_ value: CmuxNextPageContract.JSONValue) -> CmuxNextDaemon.JSONValue {
        switch value {
        case .null: .null
        case .bool(let bool): .bool(bool)
        case .number(let number): .number(number)
        case .string(let string): .string(string)
        case .array(let array): .array(array.map(daemonJSON))
        case .object(let object): .object(object.mapValues(daemonJSON))
        }
    }

    /// ``efforts`` without a level the app has no name for (``named(_:)``): what the Effort rows offer.
    var namedEfforts: [(value: String, title: String)] { Self.named(efforts) }

    /// The levels the app has a name for: one it does not know shows as its raw id ("ultra"), out of
    /// place in a picker (Lucas 2026-12-08: "remove ultra from here"). Every level when it knows none.
    static func named(_ efforts: [(value: String, title: String)]) -> [(value: String, title: String)] {
        let named = efforts.filter { $0.title != $0.value }
        return named.isEmpty ? efforts : named
    }

    /// "Default (value)", or "Default" when the brain did not say (or says "default").
    /// Rust's `chief_settings.defaultTitled`.
    static func titled(_ value: String?) -> String {
        (try? HomeRules.call("chief_settings.defaultTitled", TitledRequest(value: value, strings: HomeChiefRuleStrings())))
            ?? HomeEngineStrings.defaultValue
    }

    private nonisolated struct Request: Encodable {
        var snapshot: HomeChiefSnapshotWire
        var recents: [String]
        var listed: [String]
        var strings: HomeChiefRuleStrings
    }

    private nonisolated struct TitledRequest: Encodable {
        var value: String?
        var strings: HomeChiefRuleStrings
    }

    private nonisolated struct Pick: Decodable {
        var value: String
        var title: String
    }

    private nonisolated struct Reply: Decodable {
        var harnesses: [Pick]
        var models: [Pick]
        var menu: HomeChiefModelMenu.Reply
        var efforts: [Pick]
        var defaultHarness: String
        var defaultModel: String
        var defaultEffort: String
        var standingModel: String?
        var standingEffort: String?
        var offersFast: Bool
    }
}

/// ``HomeChiefSnapshot`` as the rules read and return it (cmux-home-rules `chief_settings::Snapshot`):
/// every field but the trace's turns, which stay in Swift.
nonisolated struct HomeChiefSnapshotWire: Codable {
    var harness: String?
    var model: String?
    var effort: String?
    var speed: String?
    var avatar: String?
    var routeConfigured: Bool
    var models: [ChiefEngineReport.Model]
    var efforts: [String]
    var speeds: [String]
    var effective: ChiefEngineReport.Engine?
    var compactorHarness: String?
    var compactorModel: String?
    var classifierHarness: String?
    var classifierModel: String?
    var classifierPrompt: String?
    var reactionsCanWake: String?
    var brainOff: Bool
    var computer: String?

    init(_ snapshot: HomeChiefSnapshot) {
        harness = snapshot.harness
        model = snapshot.model
        effort = snapshot.effort
        speed = snapshot.speed
        avatar = snapshot.avatar
        routeConfigured = snapshot.routeConfigured
        models = snapshot.models
        efforts = snapshot.efforts
        speeds = snapshot.speeds
        effective = snapshot.effective
        compactorHarness = snapshot.compactorHarness
        compactorModel = snapshot.compactorModel
        classifierHarness = snapshot.classifierHarness
        classifierModel = snapshot.classifierModel
        classifierPrompt = snapshot.classifierPrompt
        reactionsCanWake = snapshot.reactionsCanWake
        brainOff = snapshot.brainOff
        computer = snapshot.computer
    }

    /// The snapshot these fields make, with `turns` (the rules never see the trace).
    func snapshot(turns: [HomeEngineTurn]) -> HomeChiefSnapshot {
        var snapshot = HomeChiefSnapshot(harness: harness, model: model, effort: effort, speed: speed, avatar: avatar, turns: turns)
        snapshot.routeConfigured = routeConfigured
        snapshot.models = models
        snapshot.efforts = efforts
        snapshot.speeds = speeds
        snapshot.effective = effective
        snapshot.compactorHarness = compactorHarness
        snapshot.compactorModel = compactorModel
        snapshot.classifierHarness = classifierHarness
        snapshot.classifierModel = classifierModel
        snapshot.classifierPrompt = classifierPrompt
        snapshot.reactionsCanWake = reactionsCanWake
        snapshot.brainOff = brainOff
        snapshot.computer = computer
        return snapshot
    }
}
