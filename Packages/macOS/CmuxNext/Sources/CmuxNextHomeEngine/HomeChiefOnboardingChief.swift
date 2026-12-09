public import CmuxNextHome
public import CmuxNextDaemon
public import CmuxNextHomeModel
import CmuxNextWakeups
public import Foundation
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
    /// The permission mode the DEV simulation shows (nil: the real setting); never written.
    public internal(set) var simulatedMode: ChiefPermissionMode?
    @ObservationIgnored let source: any HomeChiefEngineSource
    @ObservationIgnored private let catalogs: @MainActor () async -> JSONValue?
    @ObservationIgnored private let healths: @MainActor () async -> JSONValue?
    @ObservationIgnored private let signIns: @MainActor (String) async -> Void
    @ObservationIgnored private let installs: @MainActor (String) async -> Void
    @ObservationIgnored private let renames: @MainActor (String) async -> HomeChiefRenameFailure?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored var shown: HomeChiefSnapshot?
    /// This Mac's model catalog (`_acpmux/models`); nil until read.
    @ObservationIgnored var catalog: JSONValue?
    /// The person's picks, shown before (and whatever) the brain answers.
    @ObservationIgnored var picked = Picks()
    /// The newest read or write: an older one's answer never undoes a newer pick.
    @ObservationIgnored private var newest = 0
    /// The startup check: what this Mac has signed in, whether it still reads, and the default it found.
    @ObservationIgnored var accounts: [HomeChiefOnboardingEngine.Account] = []
    @ObservationIgnored var detection = HomeChiefOnboardingEngine.Detection.checking
    @ObservationIgnored var detected: HomeChiefOnboardingEngine.Detected?
    @ObservationIgnored var simulation = HomeChiefOnboardingSimulation.live
    /// The live check's answer and picks, kept while a DEV simulation shows.
    @ObservationIgnored var live: Live?
    /// The people waiting for the check to end (a message sent while it ran).
    @ObservationIgnored private var waiters: [CheckedContinuation<Void, Never>] = []
    /// Bounds the startup check: a harness that does not answer never holds the person's first message.
    @ObservationIgnored private let checkLimit = DemandTimer(owner: "HomeChiefOnboardingChief.check")
    @ObservationIgnored private var checkID = 0

    struct Picks: Equatable {
        var harness: String?
        /// Set: the person picked a model (nil inside: Default).
        var model: String??
        var effort: String?
    }

    struct Live {
        var picked: Picks
        var accounts: [HomeChiefOnboardingEngine.Account]
        var detection: HomeChiefOnboardingEngine.Detection
        var detected: HomeChiefOnboardingEngine.Detected?
    }

    /// The flag that the check's default was applied once on this install (never twice: a later pick is the person's).
    static let autoAppliedKey = "home.firstRun.chiefOnboarding.autoApplied"
    /// The longest the startup check holds a message.
    static let checkTimeout: Duration = .seconds(4)

    /// - Parameters:
    ///   - source: The brain that answers this Chief.
    ///   - catalog: This Mac's model catalog (`_acpmux/models`), nil when it could not be read.
    ///   - health: This Mac's harness sign-ins (`_acpmux/harness/health`, its `harnesses` rows), nil when it could not be read.
    ///     It reads files and runs no Keychain prompt.
    ///   - signIn: Starts harness `id`'s own sign-in.
    ///   - install: Installs harness `id` on this Mac.
    ///   - rename: Renames the Chief; nil when the name was saved, else why not.
    ///   - defaults: Where the once-per-install auto-apply flag lives.
    public init(source: any HomeChiefEngineSource, catalog: @escaping @MainActor () async -> JSONValue? = HomeChiefOnboardingChief.noRead,
                health: @escaping @MainActor () async -> JSONValue? = HomeChiefOnboardingChief.noRead,
                signIn: @escaping @MainActor (String) async -> Void = HomeChiefOnboardingChief.noAction,
                install: @escaping @MainActor (String) async -> Void = HomeChiefOnboardingChief.noAction,
                rename: @escaping @MainActor (String) async -> HomeChiefRenameFailure?, defaults: UserDefaults = .standard) {
        self.source = source
        catalogs = catalog
        healths = health
        signIns = signIn
        installs = install
        renames = rename
        self.defaults = defaults
    }

    /// The defaults of ``init(source:catalog:health:signIn:install:rename:defaults:)``: named functions, not async
    /// closure literals, which Swift 6.3.3 can link with the wrong async context size (crash_ratchet's
    /// async_closure_default_arg, cx-bsue).
    nonisolated public static func noRead() async -> JSONValue? { nil }
    nonisolated public static func noAction(_ id: String) async {}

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
        return run { source async throws(HomeChiefEngineError) -> HomeChiefSnapshot in try await source.read() }
    }

    /// The startup check: reads the engine, the model catalog and this Mac's sign-ins, then (with `autoApply`, once
    /// per install) switches Chief to the best signed-in harness: Claude, then Antigravity, then Codex, else
    /// Particle-1. It ends within ``checkTimeout``; a check that runs out applies nothing and says what runs now.
    /// - Parameter autoApply: Whether the check may change the engine (the first run; not a reopened Meet Chief).
    /// - Returns: The check; it ends with its answer.
    @discardableResult
    public func check(autoApply: Bool) -> Task<Void, Never> {
        checkID += 1
        let id = checkID, pickedAtStart = picked
        detection = .checking
        show()
        checkLimit.schedule(after: Self.checkTimeout) { @MainActor [weak self] in
            guard let self, checkID == id, detection == .checking else { return }
            resolve(applied: nil)
        }
        // task-owner: one startup check; bounded by checkLimit, and a newer check drops its answer
        return Task { [weak self] in
            guard let self else { return }
            let read = await catalogs()
            catalog = read ?? catalog
            let rows = await healths()
            newest += 1
            let readID = newest, source = source
            let snapshot: HomeChiefSnapshot?
            do throws(HomeChiefEngineError) { snapshot = try await source.read() } catch { snapshot = nil }
            guard checkID == id else { return }
            if newest == readID, let snapshot { shown = snapshot }
            let found = rows.map(Self.accounts(from:))
            live?.accounts = found ?? []
            if simulation == .live { accounts = found ?? [] }
            // A late answer (the check ran out first) still fills the sign-ins the picker lists, and applies nothing.
            guard detection == .checking else { return show() }
            // No sign-ins read (the health op failed): nothing is applied, Chief says what runs now.
            guard let found else { return resolve(applied: nil) }
            let winner = Self.winner(found, catalog: catalog, shown: shown)
            // A pick the person made while the check ran wins over the default.
            let apply = autoApply && simulation == .live && picked == pickedAtStart && !defaults.bool(forKey: Self.autoAppliedKey)
            if apply {
                defaults.set(true, forKey: Self.autoAppliedKey)
                pick(winner)
            }
            resolve(applied: apply ? winner : nil)
        }
    }

    /// Waits until the startup check ends (at once when it is not running).
    public func untilResolved() async {
        guard detection == .checking else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// The check ended: Chief's "By default" line says what runs now (`applied`: what the check switched to).
    func resolve(applied winner: Winner?) {
        checkLimit.cancel()
        detection = .resolved
        show()
        let none = winner?.harness == HomeChiefOnboardingEngine.particle
            || (winner == nil && !accounts.contains { $0.ready && $0.id != HomeChiefOnboardingEngine.particle } && !accounts.isEmpty)
        if let engine, let harness = engine.harness {
            let account = engine.account(harness)
            detected = .init(harness: harness, modelTitle: engine.shortModelTitle, authSource: account?.authSource,
                             endpoint: account?.endpoint, noneSignedIn: none)
        } else {
            detected = nil
        }
        show()
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.resume() }
    }

    /// Installs harness `id` on this Mac, then checks again (applying nothing). A DEV simulation installs nothing.
    @discardableResult
    public func install(_ id: String) -> Task<Void, Never> {
        // task-owner: one install; the check after it is bounded
        Task { [weak self] in
            guard let self, simulation == .live else { return }
            await installs(id)
            check(autoApply: false)
        }
    }

    /// Starts harness `id`'s own sign-in, then checks again (applying nothing). A DEV simulation signs in nothing.
    @discardableResult
    public func signIn(_ id: String) -> Task<Void, Never> {
        // task-owner: one sign-in start; the check after it is bounded
        Task { [weak self] in
            guard let self, simulation == .live else { return }
            await signIns(id)
            check(autoApply: false)
        }
    }

    /// The person picked harness `id`: shown at once, on its own default model and effort, and written behind it.
    @discardableResult
    public func pickHarness(_ id: String) -> Task<Void, Never> {
        // The harness on now: its model and effort stay, as the brain keeps them (`harnessPick`).
        guard id != currentHarness else { return Task {} }
        picked = Picks(harness: id, model: .some(nil), effort: nil)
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

    func write(_ fields: [String: String?]) -> Task<Void, Never> {
        // A DEV simulation shows picks and writes nothing.
        guard simulation == .live else { return Task {} }
        return run { source async throws(HomeChiefEngineError) -> HomeChiefSnapshot in try await source.set(fields) }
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
        var engine = Self.engine(shown, picked: picked, catalog: catalog)
        engine.accounts = accounts
        engine.detection = detection
        engine.detected = detected
        engine.simulation = simulation
        self.engine = engine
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
        let modelTitle = shownModel.map { value in models.first { $0.value == value }?.title ?? knownTitles[value] ?? value }
            ?? titles.defaultModel
        let efforts = titles.namedEfforts.map { HomeChiefOnboardingEngine.Item(value: $0.value, title: $0.title) }
        // A picked effort the catalog lists no levels for (a DEV simulation, a model this Mac has not listed) still shows.
        let shownEffort = effort.flatMap { value in efforts.isEmpty || efforts.contains { $0.value == value } ? value : nil }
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
    /// Pure (no state of this type): `nonisolated`, so a caller off the main actor can decode a catalog too.
    nonisolated static func catalogModels(_ harness: String, catalog: JSONValue?, keepDefault: Bool = false) -> [ChiefEngineReport.Model] {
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
