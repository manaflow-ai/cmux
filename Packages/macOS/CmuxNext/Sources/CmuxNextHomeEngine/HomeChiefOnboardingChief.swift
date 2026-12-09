public import CmuxNextHome
public import CmuxNextDaemon
public import CmuxNextHomeModel
import Foundation
public import Observation

/// The Chief that Meet Chief introduces (``ChiefOnboarding/follow(in:conversation:store:archivedChiefs:registry:chief:)``):
/// it reads and writes the brain's engine (``HomeChiefEngineSource``, as the Chief settings card does, through the
/// same rules: `chief_settings.engineTitles`, `harnessPick`), runs the startup check, and hands a first message on.
///
/// The startup check is safe and silent: this Mac's harness health (`_acpmux/harness/health`: no Keychain prompt, no
/// chat turn) and its model catalog (`_acpmux/models`). It names the harness Chief runs on by default, in this
/// order: Claude, Antigravity, Codex (``winner(_:catalog:)``); with none of them signed in, Chief offers Particle-1
/// and the sign-ins. The default is written once, and only for a Chief whose engine the person never chose.
///
/// A pick is optimistic: it shows at once and the engine is written behind it, with no harness check and no failure
/// note. The models and efforts are the picked harness's own, from the catalog, titled by the same `engineTitles`
/// rules as the settings card.
///
/// ```swift
/// HomeChiefOnboardingChief(source: control.engineSource(), catalog: { try? await harnesses.models() },
///                          health: { try? await harnesses.health() }, keep: { await keep($0) }, rename: { await rename($0) })
/// ```
@MainActor
@Observable
public final class HomeChiefOnboardingChief {
    /// The engine Meet Chief shows; nil until the brain or the catalog first answers.
    public private(set) var engine: HomeChiefOnboardingEngine?
    /// What the startup check found (or the DEV bar's preview of it).
    public private(set) var setup = HomeChiefOnboardingSetup.checking
    /// The message the person sent while the check ran; it goes once the check answers.
    public private(set) var held: String?
    /// The last rename did not take.
    public private(set) var renameFailed = false
    /// The permission mode picked inside a DEV preview: shown, never written; nil outside a preview.
    public var previewMode: ChiefPermissionMode?
    /// The startup check's two daemon reads with their errors (``HomeChiefOnboardingProbe``); `fresh` asks the daemon
    /// to check the harnesses again, not for its last answer: the person may have signed in since
    /// (``refresh(fresh:)``). Nil reads through `catalog` and `health`, which report no error.
    @ObservationIgnored public var probe: (@MainActor (_ fresh: Bool) async -> HomeChiefOnboardingProbe)?
    /// A fresh check is under way: a second one waits for the next ask, and the rows say so (`setup.rechecking`).
    @ObservationIgnored private var rechecking = false
    /// When the DEV preview on screen was picked: its faults are dated then.
    @ObservationIgnored private var simulatedAt = Date()
    @ObservationIgnored private let source: any HomeChiefEngineSource
    @ObservationIgnored private let catalogs: @MainActor () async -> JSONValue?
    @ObservationIgnored private let healths: @MainActor () async -> [JSONValue]?
    @ObservationIgnored private let keeps: @MainActor ([String]) async -> Void
    @ObservationIgnored private let renames: @MainActor (String) async -> HomeChiefRenameFailure?
    @ObservationIgnored private var shown: HomeChiefSnapshot?
    /// This Mac's model catalog (`_acpmux/models`); nil until read.
    @ObservationIgnored private var catalog: JSONValue?
    /// The person's picks, shown before (and whatever) the brain answers.
    @ObservationIgnored private var picked = Picks()
    /// The newest read or write: an older one's answer never undoes a newer pick.
    @ObservationIgnored private var newest = 0
    /// This Mac's own answer to the startup check (``setup`` may show a DEV preview instead).
    @ObservationIgnored private var live = HomeChiefOnboardingSetup.checking
    /// The DEV bar's preview, and the picks made inside it: they change nothing on the brain.
    @ObservationIgnored private var simulation = HomeChiefOnboardingSimulation.live
    @ObservationIgnored private var simulated = Picks()
    /// The startup check under way or done.
    @ObservationIgnored private var check: Task<Void, Never>?
    /// The default was written (once per Chief shown).
    @ObservationIgnored private var applied = false
    /// The check's last default, kept for a Chief that Meet Chief starts to introduce after the check answered.
    @ObservationIgnored private var lastWinner: Winner?
    /// Whether the check's default may be written: only while Meet Chief introduces this Chief. A Chief the person
    /// already uses (its model picker opens from the header) keeps the engine it has.
    @ObservationIgnored public var writesDefault = true {
        didSet { if writesDefault, !oldValue, let lastWinner { applyDefault(lastWinner) } }
    }
    /// The messages that wait for the check, oldest first, and the hand-off that sends them.
    @ObservationIgnored private var pending: [String] = []
    @ObservationIgnored private var sending: Task<Void, Never>?

    struct Picks: Equatable {
        var harness: String?
        /// Set: the person picked a model (nil inside: Default).
        var model: String??
        var effort: String?
    }

    /// - Parameters:
    ///   - source: The brain that answers this Chief.
    ///   - catalog: This Mac's model catalog (`_acpmux/models`), nil when it could not be read.
    ///   - health: The daemon's last check of every harness (`_acpmux/harness/health`), nil when it could not be read.
    ///   - keep: Stores Chief's greeting as the chat's first messages, before the person's first message goes.
    ///   - rename: Renames the Chief; nil when the name was saved, else why not.
    public init(source: any HomeChiefEngineSource, catalog: @escaping @MainActor () async -> JSONValue? = { nil },
                health: @escaping @MainActor () async -> [JSONValue]? = { nil },
                keep: @escaping @MainActor ([String]) async -> Void = { _ in },
                rename: @escaping @MainActor (String) async -> HomeChiefRenameFailure?) {
        self.source = source
        catalogs = catalog
        healths = health
        keeps = keep
        renames = rename
    }

    /// Reads the engine again and runs the startup check; the task ends once both answered.
    /// - Parameter fresh: The daemon checks the harnesses again (the person came back, perhaps from a sign-in);
    ///   false reads its last answer. One fresh check runs at a time.
    @discardableResult
    public func refresh(fresh: Bool = false) -> Task<Void, Never> {
        if fresh, rechecking, let check { return check }
        if fresh {
            rechecking = true
            show()
        }
        let read = run { source async throws(HomeChiefEngineError) -> HomeChiefSnapshot in try await source.read() }
        // task-owner: one startup check (two daemon reads); ends with their answers
        let task = Task { [weak self] in
            guard let self else { return }
            let answer: HomeChiefOnboardingProbe
            if let probe {
                answer = await probe(fresh)
            } else {
                // No errors to report: a read that did not answer counts as a daemon without the call.
                let models = await catalogs(), health = await healths()
                answer = HomeChiefOnboardingProbe(health: health.map { .success($0) } ?? .failure(.unsupported),
                                                  catalog: models.map { .success($0) } ?? .failure(.unsupported))
            }
            await read.value
            if case .success(let models) = answer.catalog { catalog = models }
            if fresh { rechecking = false }
            resolve(answer)
        }
        check = task
        return task
    }

    /// Takes the check's answer: the default harness, written once where the person chose nothing yet.
    private func resolve(_ answer: HomeChiefOnboardingProbe) {
        let found = Self.setup(answer, catalog: catalog, running: liveHarness)
        live = found.setup
        lastWinner = found.winner
        if let winner = found.winner { applyDefault(winner) }
        show()
    }

    /// Writes the check's default, once, for a Chief whose engine the person never chose: a Chief with an engine of
    /// its own keeps it (Meet Chief reopened from the palette).
    private func applyDefault(_ winner: Winner) {
        guard writesDefault, !applied, let shown, shown.harness == nil, shown.model == nil, picked == Picks() else { return }
        applied = true
        var fields: [String: String?] = [:]
        if winner.harness != liveHarness { fields = HomeChiefCardRules.harnessPick(winner.harness, shown: shown, local: source.isLocal).fields }
        if let model = winner.model { fields["model"] = .some(model) }
        if let effort = winner.effort { fields["effort"] = .some(effort) }
        guard !fields.isEmpty else { return }
        picked = Picks(harness: winner.harness, model: winner.model.map { Optional.some($0) }, effort: winner.effort)
        _ = write(fields)
    }

    // MARK: Picks

    /// The person picked harness `id`: shown at once, on its own default model and effort, and written behind it.
    @discardableResult
    public func pickHarness(_ id: String) -> Task<Void, Never> {
        // The harness on now: its model and effort stay, as the brain keeps them (`harnessPick`).
        guard id != currentHarness else { return Task {} }
        guard simulation == .live else {
            simulated = Picks(harness: id, model: .some(nil), effort: nil)
            show()
            return Task {}
        }
        picked = Picks(harness: id, model: .some(nil), effort: nil)
        show()
        return write(HomeChiefCardRules.harnessPick(id, shown: shown, local: source.isLocal).fields)
    }

    /// The person picked model `value` (nil: the harness's default); an effort the model does not take is
    /// cleared with it. The row that stands for the default, picked while no model is chosen, writes
    /// nothing, so the Chief keeps following the harness's default.
    @discardableResult
    public func pickModel(_ value: String?) -> Task<Void, Never> {
        guard simulation == .live else {
            simulated.model = .some(value)
            simulated.effort = nil
            show()
            return Task {}
        }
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

    /// The person picked model `value` of harness `id`: one write for both when the harness changes.
    @discardableResult
    public func pick(harness id: String, model value: String?) -> Task<Void, Never> {
        guard id != currentHarness else { return pickModel(value) }
        guard simulation == .live else {
            simulated = Picks(harness: id, model: .some(value), effort: nil)
            show()
            return Task {}
        }
        picked = Picks(harness: id, model: .some(value), effort: nil)
        show()
        var fields = HomeChiefCardRules.harnessPick(id, shown: shown, local: source.isLocal).fields
        fields["model"] = .some(value)
        return write(fields)
    }

    /// The person picked effort `value`.
    @discardableResult
    public func pickEffort(_ value: String) -> Task<Void, Never> {
        guard simulation == .live else {
            simulated.effort = value
            show()
            return Task {}
        }
        picked.effort = value
        show()
        return write(["effort": value])
    }

    /// The person named the Chief `name`; an empty name is not sent.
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

    /// DEV: shows `simulation` in place of this Mac's own answer. Picks made while it shows change the preview
    /// only; `live` shows this Mac's own again.
    public func simulate(_ simulation: HomeChiefOnboardingSimulation) {
        self.simulation = simulation
        simulatedAt = Date()
        simulated = Picks()
        previewMode = nil
        show()
    }

    // MARK: The first message

    /// Chief's greeting as the chat keeps it: who Chief is, what it does and what it runs on (this Mac's own
    /// answer, never a DEV preview).
    public var greeting: [String] {
        var state = HomeChiefOnboardingState(step: .meet, index: 0, count: 1, mode: .default, canChooseMode: false, modeManaged: false,
                                             autoRoute: false, writeFailed: false,
                                             engine: Self.engine(shown, picked: picked, catalog: catalog))
        state.setup = live
        return state.greeting
    }

    /// Stores Chief's greeting as the chat's first messages once the startup check answered (the owner keeps one
    /// copy however often it is asked).
    public func keepGreeting() async {
        await check?.value
        await keeps(greeting)
    }

    /// The person sent `text` while Meet Chief shows: it is held (and shown as sent) until the startup check
    /// answered, then Chief's greeting is stored as the chat's first messages and `deliver` sends the text after it.
    /// - Parameters:
    ///   - text: The message.
    ///   - deliver: Sends one held message to the Chief (the transcript's own send).
    public func send(_ text: String, deliver: @escaping @MainActor (String) -> Void) {
        pending.append(text)
        held = pending.joined(separator: "\n")
        guard sending == nil else { return }
        // task-owner: one hand-off; ends once the held messages went
        sending = Task { [weak self] in
            guard let self else { return }
            await keepGreeting()
            let texts = pending
            pending = []
            held = nil
            sending = nil
            for text in texts { deliver(text) }
        }
    }

    // MARK: Engine reads and writes

    private func write(_ fields: [String: String?]) -> Task<Void, Never> {
        run { source async throws(HomeChiefEngineError) -> HomeChiefSnapshot in try await source.set(fields) }
    }

    /// Runs one read or write of the engine, then shows its answer.
    private func run(_ body: @escaping @Sendable (any HomeChiefEngineSource) async throws(HomeChiefEngineError) -> HomeChiefSnapshot)
        -> Task<Void, Never> {
        newest += 1
        let id = newest, source = source
        // task-owner: one engine read or write; a newer one drops its answer
        return Task { [weak self] in
            let result: Result<HomeChiefSnapshot, HomeChiefEngineError>
            do throws(HomeChiefEngineError) { result = .success(try await body(source)) } catch { result = .failure(error) }
            guard let self, newest == id else { return }
            // An engine that did not take is not reported here: the pick stays.
            if case .success(let snapshot) = result { shown = snapshot }
            show()
        }
    }

    /// The harness the brain runs on under the person's own pick (never a DEV preview's).
    private var liveHarness: String? {
        picked.harness ?? shown.flatMap { HomeChiefOnboardingEngine.card(for: $0.harness ?? $0.effective?.harness ?? ChiefBackend.claude.id) }
    }

    /// The harness Meet Chief shows: the preview's while one shows, else the brain's under the person's pick.
    private var currentHarness: String? {
        simulation == .live ? liveHarness : simulated.harness ?? HomeChiefOnboardingPreview(simulation, at: simulatedAt).harness
    }

    /// Shows the brain's last answer under the person's picks, or the DEV preview.
    private func show() {
        guard simulation == .live else {
            let preview = HomeChiefOnboardingPreview(simulation, at: simulatedAt)
            var shown = preview.setup
            shown.rechecking = rechecking
            setup = shown
            engine = preview.engine(picks: simulated)
            return
        }
        var found = live
        found.rechecking = rechecking && found.phase != .checking
        setup = found
        engine = Self.engine(shown, picked: picked, catalog: catalog)
    }

    /// The engine for `snapshot` under `picked`; with no snapshot yet (the brain has not answered), the catalog's
    /// own models for the picked harness.
    static func engine(_ snapshot: HomeChiefSnapshot?, picked: Picks = Picks(), catalog: JSONValue? = nil) -> HomeChiefOnboardingEngine {
        let harnesses = HomeChiefOnboardingEngine.offered
        guard let snapshot else {
            guard catalog != nil || picked.harness != nil else {
                return HomeChiefOnboardingEngine(harnesses: harnesses, harness: nil, models: [], model: nil, modelTitle: "", efforts: [],
                                                 effort: nil, busy: true)
            }
            return catalogEngine(harness: picked.harness ?? ChiefBackend.claude.id, picks: picked, catalog: catalog)
        }
        let running = HomeChiefOnboardingEngine.card(for: snapshot.harness ?? snapshot.effective?.harness ?? ChiefBackend.claude.id)
        let harness = picked.harness ?? running
        let model = picked.model ?? snapshot.model
        let effort = picked.harness == nil || picked.effort != nil ? picked.effort ?? snapshot.effort ?? snapshot.effective?.effort : nil
        let titles = HomeChiefEngineTitles(view(of: snapshot, harness: harness, running: running, model: model, effort: effort,
                                                catalog: catalog))
        // One flat list: the families' headers are left out (Lucas 2026-12-08: "no need to have the categories").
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
        let groups = harnesses.map { offered in
            HomeChiefOnboardingEngine.Group(id: offered.id, title: offered.title,
                                            models: offered.id == harness ? models : catalogItems(offered.id, catalog: catalog))
        }
        return HomeChiefOnboardingEngine(harnesses: harnesses, harness: harness, models: models, model: shownModel, modelTitle: modelTitle,
                                         efforts: efforts, effort: shownEffort, groups: groups, modelChosen: model != nil)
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
