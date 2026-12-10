public import CmuxNextHome
public import CmuxNextDaemon
import CmuxNextHomeModel
import Foundation
public import Observation

/// The Chief that Meet Chief sets up (``ChiefOnboarding/follow(in:conversation:store:archivedChiefs:registry:chief:)``):
/// the harness step reads and writes its brain's engine (``HomeChiefEngineSource``, as the Chief settings card does,
/// through the same rules: `chief_settings.engineTitles`, `harnessPick`), and the customize step renames it.
///
/// A pick is optimistic (Lucas 2026-12-08: "just optimistically let the user choose, and after we'll get them to
/// set up"): the card shows it at once and the engine is written behind it, with no harness check and no failure
/// note. The model menu and the efforts are the picked harness's own, from this Mac's model catalog
/// (`_acpmux/models`, as the agent pane's picker), titled by the same `engineTitles` rules as the settings card, so
/// Antigravity offers its Gemini models and each model only the efforts it takes.
///
/// ```swift
/// HomeChiefOnboardingChief(source: control.engineSource(), catalog: { try? await harnesses.models() }, rename: { await rename($0) })
/// ```
@MainActor
@Observable
public final class HomeChiefOnboardingChief {
    /// The harness step's engine; nil until the brain first answers.
    public private(set) var engine: HomeChiefOnboardingEngine?
    /// The last rename did not take.
    public private(set) var renameFailed = false
    @ObservationIgnored let source: any HomeChiefEngineSource
    @ObservationIgnored private let catalogs: @MainActor () async -> JSONValue?
    @ObservationIgnored private let renames: @MainActor (String) async -> HomeChiefRenameFailure?
    /// This Mac's harness setup (install, sign-in); nil keeps the step as before: picks only.
    @ObservationIgnored let setupSource: (any ChiefOnboardingSetup)?
    /// Each offered harness's setup, by id, as acpmux last reported it.
    @ObservationIgnored var setups: [String: HomeChiefOnboardingEngine.Setup] = [:]
    @ObservationIgnored var activity: HomeChiefOnboardingEngine.Activity?
    @ObservationIgnored var ways: [String: String] = [:]
    /// The sign-in under way, for Cancel.
    @ObservationIgnored var loginID: String?
    /// The install or sign-in under way.
    @ObservationIgnored var work: Task<Void, Never>?
    /// Readiness reads started; only the newest one's answer shows.
    @ObservationIgnored var setupReads = 0
    @ObservationIgnored var shown: HomeChiefSnapshot?
    /// This Mac's model catalog (`_acpmux/models`); nil until read.
    @ObservationIgnored private var catalog: JSONValue?
    /// The person's picks, shown before (and whatever) the brain answers.
    @ObservationIgnored private var picked = Picks()
    /// The newest read or write: an older one's answer never undoes a newer pick.
    @ObservationIgnored private var newest = 0

    struct Picks: Equatable {
        var harness: String?
        /// Set: the person picked a model (nil inside: Default).
        var model: String??
        var effort: String?
    }

    /// - Parameters:
    ///   - source: The brain that answers this Chief.
    ///   - catalog: This Mac's model catalog (`_acpmux/models`), nil when it could not be read.
    ///   - rename: Renames the Chief; nil when the name was saved, else why not.
    ///   - setup: This Mac's harness setup (install, sign-in); nil offers picks only.
    public init(source: any HomeChiefEngineSource, catalog: @escaping @MainActor () async -> JSONValue? = { nil },
                rename: @escaping @MainActor (String) async -> HomeChiefRenameFailure?, setup: (any ChiefOnboardingSetup)? = nil) {
        self.source = source
        catalogs = catalog
        renames = rename
        setupSource = setup
    }

    /// Reads the engine and the model catalog again and shows them.
    @discardableResult
    public func refresh() -> Task<Void, Never> {
        // task-owner: one catalog read; ends with its answer
        Task { [weak self] in
            guard let self else { return }
            let read = await catalogs()
            catalog = read ?? catalog
            show()
        }
        readSetups()
        return run { source async throws(HomeChiefEngineError) -> HomeChiefSnapshot in try await source.read() }
    }

    /// The person picked harness `id`: shown at once, on its own default model and effort, and written behind it.
    @discardableResult
    public func pickHarness(_ id: String) -> Task<Void, Never> {
        // The harness on now: its model and effort stay, as the brain keeps them (`harnessPick`).
        guard id != currentHarness else { return Task {} }
        picked = Picks(harness: id, model: .some(nil), effort: nil)
        readSetups()
        show()
        return write(HomeChiefCardRules.harnessPick(id, shown: shown, local: source.isLocal).fields)
    }

    /// The person picked model `value` (nil: the harness's default); an effort the model does not take is
    /// cleared with it. The row that stands for the default, picked while no model is chosen, writes
    /// nothing, so the Chief keeps following the harness's default.
    @discardableResult
    public func pickModel(_ value: String?) -> Task<Void, Never> {
        if let engine, !engine.modelChosen, value == engine.model { return Task {} }
        picked.model = .some(value)
        // The settings card's rule: a model that takes no Fast clears Fast with it.
        var fields = HomeChiefCardRules.modelPick(value, shown: shown)
        if let effort = engine?.effort, !Self.efforts(of: value, harness: currentHarness, catalog: catalog, shown: shown).contains(effort) {
            picked.effort = nil
            fields["effort"] = .some(nil)
        }
        show()
        return write(fields)
    }

    /// The person picked effort `value`.
    @discardableResult
    public func pickEffort(_ value: String) -> Task<Void, Never> {
        picked.effort = value
        show()
        return write(["effort": value])
    }

    /// The person named the Chief `name`; an empty name or the same one is not sent.
    @discardableResult
    public func rename(to name: String) -> Task<Void, Never>? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        renameFailed = false
        // task-owner: one rename; ends with its answer
        return Task { [weak self] in
            guard let self else { return }
            renameFailed = await renames(name) != nil
        }
    }

    @discardableResult
    func write(_ fields: [String: String?]) -> Task<Void, Never> {
        run { source async throws(HomeChiefEngineError) -> HomeChiefSnapshot in try await source.set(fields) }
    }

    /// Runs one read or write of the engine, then shows its answer, or why it failed.
    private func run(_ body: @escaping @Sendable (any HomeChiefEngineSource) async throws(HomeChiefEngineError) -> HomeChiefSnapshot)
        -> Task<Void, Never> {
        newest += 1
        let id = newest, source = source
        // task-owner: one engine read or write; a newer one drops its answer
        return Task { [weak self] in
            let result: Result<HomeChiefSnapshot, HomeChiefEngineError>
            do throws(HomeChiefEngineError) { result = .success(try await body(source)) } catch { result = .failure(error) }
            guard let self, newest == id else { return }
            // An engine that did not take is not reported here: the pick stays, and setup follows after onboarding.
            if case .success(let snapshot) = result { shown = snapshot }
            show()
        }
    }

    /// The harness the card shows: the person's pick, else the brain's.
    var currentHarness: String? {
        picked.harness ?? shown.flatMap { HomeChiefOnboardingEngine.card(for: $0.harness ?? $0.effective?.harness ?? ChiefBackend.claude.id) }
    }

    /// Shows the brain's last answer under the person's picks.
    func show() {
        var next = Self.engine(shown, picked: picked, catalog: catalog)
        next.setups = Self.setups(setups, running: shown.map { $0.harness ?? $0.effective?.harness ?? ChiefBackend.claude.id })
        next.activity = activity
        next.ways = ways
        engine = next
    }

    /// `read` with the Claude card ready while the Chief runs on a Claude route of its own (`claude-sr2`, `claude-cr`):
    /// the route brings its own sign-in, so the card neither asks to set up Claude Code nor holds Continue.
    static func setups(_ read: [String: HomeChiefOnboardingEngine.Setup], running: String?) -> [String: HomeChiefOnboardingEngine.Setup] {
        let claude = ChiefBackend.claude.id
        guard let running, running != claude, HomeChiefOnboardingEngine.card(for: running) == claude else { return read }
        var setups = read
        setups[claude] = .init(state: .ready, ways: read[claude]?.ways ?? [])
        return setups
    }

    /// The card's engine for `snapshot` under `picked` (nil snapshot: nothing read yet).
    static func engine(_ snapshot: HomeChiefSnapshot?, picked: Picks = Picks(), catalog: JSONValue? = nil) -> HomeChiefOnboardingEngine {
        let harnesses = HomeChiefOnboardingEngine.offered
        guard let snapshot else {
            return HomeChiefOnboardingEngine(harnesses: harnesses, harness: picked.harness, models: [], model: nil, modelTitle: "",
                                             efforts: [], effort: nil, busy: picked.harness == nil)
        }
        let running = HomeChiefOnboardingEngine.card(for: snapshot.harness ?? snapshot.effective?.harness ?? ChiefBackend.claude.id)
        let harness = picked.harness ?? running
        let model = picked.model ?? snapshot.model
        let effort = picked.harness == nil || picked.effort != nil ? picked.effort ?? snapshot.effort ?? snapshot.effective?.effort : nil
        let titles = HomeChiefEngineTitles(view(of: snapshot, harness: harness, running: running, model: model, effort: effort,
                                                catalog: catalog))
        // One flat menu: the families' headers are left out (Lucas 2026-12-08: "no need to have the categories").
        var models: [HomeChiefOnboardingEngine.Item] = []
        for case .model(let item) in titles.menu.entries { models.append(.init(value: item.value, title: item.title)) }
        // No "Default" item: while no model is chosen the row of the model that runs is checked, so the
        // card says "Opus 5.5" (Lucas 2026-12-08). A pinned FFI older than the standing rows keeps Default.
        let standing = model == nil ? titles.standingModel : nil
        if model == nil, standing == nil || models.isEmpty { models.insert(.init(value: nil, title: titles.defaultModel), at: 0) }
        let shownModel = model ?? standing
        let modelTitle = shownModel.map { value in models.first { $0.value == value }?.title ?? value } ?? titles.defaultModel
        let efforts = titles.namedEfforts.map { HomeChiefOnboardingEngine.Item(value: $0.value, title: $0.title) }
        let shownEffort = effort.flatMap { value in efforts.contains { $0.value == value } ? value : nil }
            ?? titles.standingEffort.flatMap { value in efforts.contains { $0.value == value } ? value : nil }
            ?? (harness == running ? snapshot.effective?.effort : nil)
        return HomeChiefOnboardingEngine(harnesses: harnesses, harness: harness, models: models, model: shownModel, modelTitle: modelTitle,
                                         efforts: efforts, effort: shownEffort, modelChosen: model != nil)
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

    /// `harness`'s models in the catalog (`_acpmux/models` `harnesses[].models`), in the catalog's top order first,
    /// without the ones this account cannot run. `keepDefault` keeps acpmux's "default" row, whose
    /// `resolvedModel` says which model the harness's default runs.
    static func catalogModels(_ harness: String, catalog: JSONValue?, keepDefault: Bool = false) -> [ChiefEngineReport.Model] {
        guard let entries = catalog?["harnesses"]?.arrayValue,
              let entry = entries.first(where: { $0["harness"]?.stringValue == harness }),
              let rows = entry["models"]?.arrayValue else { return [] }
        let decoder = JSONDecoder()
        let models = rows.compactMap { row -> ChiefEngineReport.Model? in
            guard row["unavailable"] == nil, let id = row["id"]?.stringValue, keepDefault || id != "default" else { return nil }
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
}
