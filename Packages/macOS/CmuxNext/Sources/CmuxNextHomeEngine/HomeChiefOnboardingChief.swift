public import CmuxNextHome
public import CmuxNextDaemon
import AppKit
import CmuxNextHomeModel
import Foundation
public import Observation

/// Drives Meet Chief's zero-friction startup auto-pick, safe non-interactive auth check,
/// 3-column Liquid Glass model picker data, zero-agent Particle-1 fallback, and DEV scenario simulator.
@MainActor
@Observable
public final class HomeChiefOnboardingChief {
    /// Current rendered engine state for Meet Chief's UI.
    public private(set) var engine: HomeChiefOnboardingEngine?
    /// Active DEV scenario simulator mode (`.live` in production and by default in DEV).
    public private(set) var simulation: HomeChiefOnboardingEngine.SimulationScenario = .live

    /// Invoked once the live startup probe resolves into `.ready` (or when the person activates a harness
    /// after `.noAgentsConnected`), allowing the transcript to flush any prompt queued while checking.
    @ObservationIgnored public var onReadyForChat: (@MainActor () -> Void)?
    /// Invoked when the person triggers Sign in / Install for a harness id (`claude`, `antigravity`, `codex`, `cmux`).
    @ObservationIgnored public var onSignIn: (@MainActor (String) -> Void)?
    /// Invoked whenever a harness/model/effort write succeeds so Home badges refresh immediately.
    @ObservationIgnored public var onEngineChanged: (@MainActor () -> Void)?

    @ObservationIgnored private var source: any HomeChiefEngineSource
    @ObservationIgnored private let catalogs: @MainActor () async -> JSONValue?
    @ObservationIgnored private let healths: @MainActor () async -> [JSONValue]?
    @ObservationIgnored private let cmuxSignedIn: @MainActor () -> Bool
    @ObservationIgnored private let shouldAutoPick: @MainActor () -> Bool

    @ObservationIgnored private var shown: HomeChiefSnapshot?
    @ObservationIgnored private var catalog: JSONValue?
    @ObservationIgnored private var healthRows: [JSONValue] = []
    @ObservationIgnored private var healthLoaded = false
    @ObservationIgnored private var healthRetryCount = 0
    @ObservationIgnored private var isRefreshing = false
    @ObservationIgnored private var userCustomized = false
    @ObservationIgnored private var autoPickApplied = false
    @ObservationIgnored private var livePhase: HomeChiefOnboardingEngine.ProbePhase = .checking
    @ObservationIgnored private var picked = Picks()
    @ObservationIgnored private var simulatedPicked = Picks()
    @ObservationIgnored private var simulatedPhase: HomeChiefOnboardingEngine.ProbePhase?
    @ObservationIgnored private var newest = 0
    @ObservationIgnored private var probeGeneration = 0
    @ObservationIgnored private nonisolated(unsafe) var activeObserver: NSObjectProtocol?

    struct Picks: Equatable {
        var harness: String?
        /// `.some(nil)` = explicit Default; `.some(id)` = explicit model id; `nil` = unset.
        var model: String??
        var effort: String?
    }

    /// Result of evaluating the canonical auto-pick priority waterfall.
    public struct AutoPickResult: Sendable, Equatable {
        public let harnessID: String
        public let modelID: String?
        public let effort: String?
    }

    public init(source: any HomeChiefEngineSource,
                catalog: @escaping @MainActor () async -> JSONValue? = { nil },
                health: @escaping @MainActor () async -> [JSONValue]? = { [] },
                cmuxSignedIn: @escaping @MainActor () -> Bool = { false },
                shouldAutoPick: @escaping @MainActor () -> Bool = { false }) {
        self.source = source
        self.catalogs = catalog
        self.healths = health
        self.cmuxSignedIn = cmuxSignedIn
        self.shouldAutoPick = shouldAutoPick
        self.engine = Self.checkingPlaceholder(cmuxSignedIn: cmuxSignedIn())
        // Auto-detect sign-in/install completion silently when returning to cmux (zero reload button needed).
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.simulation == .live, self.livePhase == .noAgentsConnected else { return }
                self.refresh(isManualRefresh: false)
            }
        }
    }

    nonisolated deinit {
        if let observer = activeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Switches the backing engine source (e.g. when a Chief switches between local and cloud hosts).
    public func use(_ nextSource: any HomeChiefEngineSource) {
        source = nextSource
        shown = nil
        refresh()
    }

    /// Runs the safe, non-interactive startup health + catalog probe and auto-picks the top ready harness.
    @discardableResult
    public func refresh(isManualRefresh: Bool = false) -> Task<Void, Never> {
        probeGeneration += 1
        let gen = probeGeneration
        if isManualRefresh {
            isRefreshing = true
        } else if !healthLoaded {
            livePhase = .checking
        }
        show()

        let source = source
        // task-owner: one startup/refresh probe; a newer refresh supersedes it
        return Task { [weak self] in
            guard let self else { return }
            async let snapshotTask: HomeChiefSnapshot? = try? await source.read()
            async let catalogTask: JSONValue? = catalogs()
            async let healthTask: [JSONValue]? = healths()

            let (snapshot, readCatalog, readHealth) = await (snapshotTask, catalogTask, healthTask)
            guard !Task.isCancelled, probeGeneration == gen else { return }

            if let snapshot { shown = snapshot }
            if let readCatalog { catalog = readCatalog }

            // If health returned nil (e.g. daemon still starting during early launch), retry cleanly
            // instead of falsely declaring a Clean Mac with 0 agents.
            guard let readHealth else {
                isRefreshing = false
                if !healthLoaded && healthRetryCount < 5 {
                    healthRetryCount += 1
                    try? await Task.sleep(for: .milliseconds(1200))
                    guard !Task.isCancelled, probeGeneration == gen else { return }
                    refresh(isManualRefresh: false)
                } else {
                    show()
                }
                return
            }

            healthRows = readHealth
            healthLoaded = true
            healthRetryCount = 0
            isRefreshing = false

            await applyAutoPickIfNeeded()
        }
    }

    /// Evaluates the canonical priority waterfall ONLY during local first-run Meet Chief when no
    /// explicit Chief engine has been saved yet; otherwise hydrates directly from the saved brain
    /// snapshot without overwriting existing users', cloud, or named Chiefs' choices.
    private func applyAutoPickIfNeeded() async {
        let rows = Self.buildHarnessRows(health: healthRows, healthLoaded: true, catalog: catalog, snapshot: shown)
        if userCustomized, let chosen = picked.harness {
            let stillReady = chosen == HomeChiefOnboardingEngine.particle
                || rows.first(where: { $0.id == chosen })?.availability.isReady == true
            if stillReady {
                livePhase = .ready(autoPicked: false)
                show()
                if simulation == .live { onReadyForChat?() }
                return
            }
        }

        let savedExplicitHarness = shown?.harness.flatMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "default" else { return nil }
            return HomeChiefOnboardingEngine.canonicalID(for: trimmed) ?? trimmed
        }

        // Preserve any saved Chief engine, cloud Chief, or non-onboarding session without overwriting!
        if !shouldAutoPick() || !source.isLocal || savedExplicitHarness != nil {
            let effectiveHarness = savedExplicitHarness
                ?? shown?.effective?.harness.flatMap { HomeChiefOnboardingEngine.canonicalID(for: $0) }
                ?? ChiefBackend.claude.id
            picked = Picks(harness: effectiveHarness, model: .some(shown?.model), effort: shown?.effort)
            livePhase = .ready(autoPicked: false)
            show()
            if simulation == .live { onReadyForChat?() }
            return
        }

        if let winner = Self.resolveAutoPick(rows: rows, catalog: catalog, snapshot: shown) {
            picked = Picks(harness: winner.harnessID, model: .some(winner.modelID), effort: winner.effort)
            livePhase = .ready(autoPicked: true)
            show()

            let needsWrite = !autoPickApplied
                || HomeChiefOnboardingEngine.canonicalID(for: shown?.harness ?? shown?.effective?.harness ?? "") != winner.harnessID
                || (winner.modelID != nil && shown?.model != winner.modelID)
                || (winner.effort != nil && shown?.effort != winner.effort)
            if needsWrite {
                autoPickApplied = true
                let fields = Self.engineWriteFields(harnessID: winner.harnessID, modelID: winner.modelID, effort: winner.effort,
                                                    shown: shown, local: source.isLocal)
                await write(fields).value
            }
            if simulation == .live { onReadyForChat?() }
        } else {
            // 0 of [claude, antigravity, codex] ready -> offer Particle-1 fallback without auto-opting into non-ZDR.
            picked = Picks()
            livePhase = .noAgentsConnected
            show()
        }
    }

    /// Atomically applies a harness, model, and effort pick from the 3-column Liquid Glass model picker.
    @discardableResult
    public func select(harness id: String, model: String?, effort: String?) -> Task<Void, Never> {
        if simulation != .live {
            let resolvedEffort = resolveValidEffort(effort, for: model, harness: id,
                                                    catalog: Self.simulationFixture(for: simulation).catalog,
                                                    snapshot: Self.simulationFixture(for: simulation).snapshot)
            simulatedPicked = Picks(harness: id, model: .some(model), effort: resolvedEffort)
            simulatedPhase = .ready(autoPicked: false)
            show()
            return Task {}
        }

        if id == HomeChiefOnboardingEngine.particle {
            let particleRow = Self.buildParticleRow(health: healthRows, healthLoaded: healthLoaded, cmuxSignedIn: cmuxSignedIn())
            if particleRow.availability.needsSignIn {
                onSignIn?(id)
                return Task {}
            }
            userCustomized = true
            picked = Picks(harness: id, model: .some(nil), effort: nil)
            livePhase = .ready(autoPicked: false)
            show()
            let fields = Self.engineWriteFields(harnessID: id, modelID: nil, effort: nil, shown: shown, local: source.isLocal)
            return Task { [weak self] in
                guard let self else { return }
                await self.write(fields).value
                self.onReadyForChat?()
            }
        }

        let resolvedEffort = resolveValidEffort(effort, for: model, harness: id, catalog: catalog, snapshot: shown)
        userCustomized = true
        picked = Picks(harness: id, model: .some(model), effort: resolvedEffort)
        livePhase = .ready(autoPicked: false)
        show()
        let fields = Self.engineWriteFields(harnessID: id, modelID: model, effort: resolvedEffort,
                                            shown: shown, local: source.isLocal)
        return Task { [weak self] in
            guard let self else { return }
            await self.write(fields).value
            self.onReadyForChat?()
        }
    }

    private func resolveValidEffort(_ candidate: String?, for model: String?, harness id: String,
                                    catalog: JSONValue?, snapshot: HomeChiefSnapshot?) -> String? {
        guard id != HomeChiefOnboardingEngine.particle else { return nil }
        let validValues = Self.efforts(of: model, harness: id, catalog: catalog, shown: snapshot)
        guard !validValues.isEmpty else { return nil }
        let items = validValues.map { HomeChiefOnboardingEngine.Item(value: $0, title: Self.effortDisplayTitle($0)) }
        let models = Self.availableModels(for: id, catalog: catalog, snapshot: snapshot)
        let selectedRow = Self.resolvedModelRow(for: model, in: models)
        return Self.resolveEffort(explicit: candidate, effective: nil, modelDefault: selectedRow?.defaultEffort,
                                  harnessID: id, efforts: items)
    }

    /// Switches the active harness (or activates the Particle-1 fallback) using its preferred model & effort.
    @discardableResult
    public func pickHarness(_ id: String) -> Task<Void, Never> {
        let activeCatalog = simulation == .live ? catalog : Self.simulationFixture(for: simulation).catalog
        let activeSnapshot = simulation == .live ? shown : Self.simulationFixture(for: simulation).snapshot
        let preferred = Self.preferredSelection(for: id, catalog: activeCatalog, snapshot: activeSnapshot)
        return select(harness: id, model: preferred.modelID, effort: preferred.effort)
    }

    /// Changes the active model for the selected harness.
    @discardableResult
    public func pickModel(_ value: String?) -> Task<Void, Never> {
        let harness = engine?.harness ?? currentHarness ?? ChiefBackend.claude.id
        return select(harness: harness, model: value, effort: engine?.effort)
    }

    /// Changes the reasoning effort for the selected harness/model.
    @discardableResult
    public func pickEffort(_ value: String) -> Task<Void, Never> {
        let harness = engine?.harness ?? currentHarness ?? ChiefBackend.claude.id
        return select(harness: harness, model: engine?.model, effort: value)
    }

    /// DEV-only: switches simulated onboarding state without touching real `~/.config/cmux` or real Chief engine.
    public func setSimulation(_ scenario: HomeChiefOnboardingEngine.SimulationScenario) {
        simulation = scenario
        simulatedPicked = Picks()
        simulatedPhase = nil
        show()
        if scenario == .live, !healthLoaded {
            refresh()
        }
    }

    private func write(_ fields: [String: String?]) -> Task<Void, Never> {
        run { source async throws(HomeChiefEngineError) -> HomeChiefSnapshot in try await source.set(fields) }
    }

    private func run(_ body: @escaping @Sendable (any HomeChiefEngineSource) async throws(HomeChiefEngineError) -> HomeChiefSnapshot)
        -> Task<Void, Never> {
        newest += 1
        let id = newest, source = source
        // task-owner: one engine read or write; a newer one drops its answer
        return Task { [weak self] in
            let result: Result<HomeChiefSnapshot, HomeChiefEngineError>
            do throws(HomeChiefEngineError) { result = .success(try await body(source)) } catch { result = .failure(error) }
            guard let self, newest == id else { return }
            if case .success(let snapshot) = result {
                shown = snapshot
                onEngineChanged?()
            }
            show()
        }
    }

    private var currentHarness: String? {
        picked.harness ?? shown.flatMap { HomeChiefOnboardingEngine.canonicalID(for: $0.harness ?? $0.effective?.harness ?? ChiefBackend.claude.id) }
    }

    private func show() {
        if simulation == .live {
            engine = Self.buildEngine(
                snapshot: shown,
                picked: picked,
                phase: livePhase,
                catalog: catalog,
                health: healthRows,
                healthLoaded: healthLoaded,
                cmuxSignedIn: cmuxSignedIn(),
                isRefreshing: isRefreshing
            )
            return
        }
        let fixture = Self.simulationFixture(for: simulation)
        if simulation == .checking {
            engine = Self.checkingPlaceholder(cmuxSignedIn: true)
            return
        }
        let rows = Self.buildHarnessRows(health: fixture.health, healthLoaded: true, catalog: fixture.catalog, snapshot: fixture.snapshot)
        let activePhase: HomeChiefOnboardingEngine.ProbePhase
        var effectivePicks = simulatedPicked
        if let overridePhase = simulatedPhase {
            activePhase = overridePhase
        } else if let winner = Self.resolveAutoPick(rows: rows, catalog: fixture.catalog, snapshot: fixture.snapshot) {
            activePhase = .ready(autoPicked: true)
            if effectivePicks.harness == nil {
                effectivePicks = Picks(harness: winner.harnessID, model: .some(winner.modelID), effort: winner.effort)
            }
        } else {
            activePhase = .noAgentsConnected
        }
        engine = Self.buildEngine(
            snapshot: fixture.snapshot,
            picked: effectivePicks,
            phase: activePhase,
            catalog: fixture.catalog,
            health: fixture.health,
            healthLoaded: true,
            cmuxSignedIn: fixture.cmuxSignedIn,
            isRefreshing: false
        )
    }

    // MARK: - Canonical Auto-Pick & Resolution (Pure Functions)

    /// Evaluates the canonical priority waterfall `[claude, antigravity, codex]` and returns the first
    /// installed & authenticated harness with its preferred model & effort.
    public static func resolveAutoPick(rows: [HomeChiefOnboardingEngine.HarnessRow],
                                       catalog: JSONValue?,
                                       snapshot: HomeChiefSnapshot?) -> AutoPickResult? {
        for rule in HomeChiefOnboardingEngine.autoPickPriority {
            guard let row = rows.first(where: { $0.id == rule.harnessID }), row.availability.isReady else { continue }
            return preferredSelection(for: rule.harnessID, catalog: catalog, snapshot: snapshot)
        }
        return nil
    }

    /// Resolves the preferred model & effort for `harnessID` against the live/cached catalog and snapshot,
    /// falling back gracefully to the harness's reported default when a preferred slug is unavailable.
    public static func preferredSelection(for harnessID: String, catalog: JSONValue?,
                                          snapshot: HomeChiefSnapshot?) -> AutoPickResult {
        guard let rule = HomeChiefOnboardingEngine.autoPickPriority.first(where: { $0.harnessID == harnessID }) else {
            return AutoPickResult(harnessID: harnessID, modelID: nil, effort: nil)
        }
        let models = availableModels(for: harnessID, catalog: catalog, snapshot: snapshot)
        let matchedModel = matchPreferredModel(rule.preferredModels, in: models)
        let resolvedModelID: String?
        let activeRow: ChiefEngineReport.Model?
        if let matched = matchedModel {
            resolvedModelID = matched.id
            activeRow = matched
        } else if let defaultID = catalogDefaultModel(harnessID, catalog: catalog, models: models) {
            resolvedModelID = defaultID
            activeRow = resolvedModelRow(for: defaultID, in: models)
        } else {
            resolvedModelID = rule.preferredModels.first
            activeRow = nil
        }

        let supportedEfforts = activeRow?.efforts ?? []
        let resolvedEffort: String?
        if let preferredEffort = rule.preferredEffort {
            if !supportedEfforts.isEmpty {
                if supportedEfforts.contains(preferredEffort) {
                    resolvedEffort = preferredEffort
                } else if let def = activeRow?.defaultEffort, supportedEfforts.contains(def) {
                    resolvedEffort = def
                } else {
                    resolvedEffort = supportedEfforts.first
                }
            } else if let id = resolvedModelID, id.hasSuffix("-\(preferredEffort)") {
                resolvedEffort = nil
            } else {
                resolvedEffort = activeRow == nil ? preferredEffort : nil
            }
        } else {
            resolvedEffort = activeRow?.defaultEffort
        }

        return AutoPickResult(harnessID: harnessID, modelID: resolvedModelID, effort: resolvedEffort)
    }

    private static func matchPreferredModel(_ candidates: [String], in models: [ChiefEngineReport.Model]) -> ChiefEngineReport.Model? {
        for candidate in candidates {
            if let exact = models.first(where: { $0.id == candidate }) { return exact }
            if let aliased = models.first(where: { $0.aliases?.contains(candidate) == true }) { return aliased }
            if let resolved = models.first(where: { $0.resolvedModel == candidate }) { return resolved }
        }
        return nil
    }

    private static func engineWriteFields(harnessID: String, modelID: String?, effort: String?,
                                          shown: HomeChiefSnapshot?, local: Bool) -> [String: String?] {
        var fields = HomeChiefCardRules.harnessPick(harnessID, shown: shown, local: local).fields
        fields["harness"] = harnessID
        if let modelID, !modelID.isEmpty {
            fields["model"] = modelID
        } else {
            fields["model"] = .some(nil)
        }
        if let effort, !effort.isEmpty {
            fields["effort"] = effort
        } else {
            fields["effort"] = .some(nil)
        }
        return fields
    }

    static func checkingPlaceholder(cmuxSignedIn: Bool) -> HomeChiefOnboardingEngine {
        let rows = HomeChiefOnboardingEngine.primaryHarnessIDs.map { id in
            HomeChiefOnboardingEngine.HarnessRow(
                id: id,
                title: HomeChiefOnboardingStrings.harnessTitle(id),
                availability: .checking,
                authSource: "Checking…",
                endpoint: defaultEndpoint(for: id),
                models: fallbackModelOptions(for: id)
            )
        }
        let particle = HomeChiefOnboardingEngine.HarnessRow(
            id: HomeChiefOnboardingEngine.particle,
            title: HomeChiefOnboardingStrings.particleOfferTitle,
            availability: cmuxSignedIn ? .ready : .notSignedIn,
            authSource: cmuxSignedIn ? "cmux account (Free, Non-ZDR)" : "Sign in to cmux",
            endpoint: "cmux.com/v1/inference",
            isFreeFallback: true,
            models: [HomeChiefOnboardingEngine.ModelOption(value: nil, title: HomeChiefOnboardingStrings.particleOfferTitle)]
        )
        return HomeChiefOnboardingEngine(
            phase: .checking,
            harnesses: rows,
            particleFallback: particle,
            harness: nil,
            models: [],
            model: nil,
            resolvedModelTitle: "",
            efforts: [],
            effort: nil,
            resolvedEffortTitle: nil,
            authSource: "",
            endpoint: "",
            isRefreshing: true
        )
    }

    static func buildEngine(snapshot: HomeChiefSnapshot?, picked: Picks,
                            phase: HomeChiefOnboardingEngine.ProbePhase,
                            catalog: JSONValue?, health: [JSONValue], healthLoaded: Bool,
                            cmuxSignedIn: Bool, isRefreshing: Bool) -> HomeChiefOnboardingEngine {
        let harnessRows = buildHarnessRows(health: health, healthLoaded: healthLoaded, catalog: catalog, snapshot: snapshot)
        let particleRow = buildParticleRow(health: health, healthLoaded: healthLoaded, cmuxSignedIn: cmuxSignedIn)
        guard phase != .checking else {
            var placeholder = checkingPlaceholder(cmuxSignedIn: cmuxSignedIn)
            placeholder.harnesses = harnessRows
            placeholder.particleFallback = particleRow
            placeholder.isRefreshing = isRefreshing
            return placeholder
        }

        let running = snapshot.flatMap { HomeChiefOnboardingEngine.canonicalID(for: $0.harness ?? $0.effective?.harness ?? "") }
        let selectedHarness: String? = switch phase {
        case .checking, .noAgentsConnected: nil
        case .ready: picked.harness ?? running ?? ChiefBackend.claude.id
        }

        guard let harness = selectedHarness else {
            return HomeChiefOnboardingEngine(
                phase: phase,
                harnesses: harnessRows,
                particleFallback: particleRow,
                harness: nil,
                models: [],
                model: nil,
                resolvedModelTitle: "",
                efforts: [],
                effort: nil,
                resolvedEffortTitle: nil,
                authSource: "",
                endpoint: "",
                isRefreshing: isRefreshing
            )
        }

        let activeRow = harness == HomeChiefOnboardingEngine.particle
            ? particleRow
            : (harnessRows.first(where: { $0.id == harness }) ?? HarnessRowFallback(id: harness))

        let baseSnapshot = snapshot ?? HomeChiefSnapshot(harness: nil, model: nil, effort: nil, avatar: nil, turns: [])
        let explicitModel: String? = picked.model ?? (harness == running ? snapshot?.model : nil)
        let explicitEffort: String? = picked.effort ?? (harness == running ? snapshot?.effort : nil)

        let projected = view(of: baseSnapshot, harness: harness, running: running, model: explicitModel,
                             effort: explicitEffort, catalog: catalog)
        let titles = HomeChiefEngineTitles(projected)
        var models: [HomeChiefOnboardingEngine.Item] = activeRow.models.map { .init(value: $0.value, title: $0.title) }
        if models.isEmpty {
            if harness == HomeChiefOnboardingEngine.particle {
                models = [.init(value: nil, title: "Particle-1")]
            } else {
                for case .model(let item) in titles.menu.entries {
                    models.append(.init(value: item.value, title: item.title))
                }
            }
        }

        let matchedOption = activeRow.models.first(where: { $0.value == explicitModel })
            ?? (explicitModel == nil ? activeRow.models.first : nil)

        let rawModelTitle: String = if harness == HomeChiefOnboardingEngine.particle {
            "Particle-1"
        } else if let matchedOption {
            matchedOption.title
        } else if let explicitModel, !explicitModel.isEmpty {
            friendlyModelTitle(for: explicitModel)
        } else {
            titles.defaultModel
        }

        let efforts: [HomeChiefOnboardingEngine.Item] = if harness == HomeChiefOnboardingEngine.particle {
            []
        } else if let matchedOption, !matchedOption.efforts.isEmpty {
            matchedOption.efforts
        } else {
            Self.named(titles.efforts.map { HomeChiefOnboardingEngine.Item(value: $0.value, title: $0.title) })
        }

        let shownEffort = harness == HomeChiefOnboardingEngine.particle
            ? nil
            : resolveEffort(explicit: explicitEffort, effective: projected.effective?.effort,
                            modelDefault: matchedOption?.defaultEffort
                                ?? resolvedModelRow(for: explicitModel ?? projected.effective?.model, in: projected.models)?.defaultEffort,
                            harnessID: harness,
                            efforts: efforts)
        let resolvedEffortTitle = shownEffort.flatMap { value in
            efforts.first(where: { $0.value == value })?.title ?? effortDisplayTitle(value)
        } ?? inferredEffortTitle(fromModelID: explicitModel)

        return HomeChiefOnboardingEngine(
            phase: phase,
            harnesses: harnessRows,
            particleFallback: particleRow,
            harness: harness,
            models: models,
            model: explicitModel,
            resolvedModelTitle: rawModelTitle,
            efforts: efforts,
            effort: shownEffort,
            resolvedEffortTitle: resolvedEffortTitle,
            authSource: activeRow.authSource,
            endpoint: activeRow.endpoint,
            isRefreshing: isRefreshing
        )
    }

    private static func HarnessRowFallback(id: String) -> HomeChiefOnboardingEngine.HarnessRow {
        HomeChiefOnboardingEngine.HarnessRow(
            id: id,
            title: HomeChiefOnboardingStrings.harnessTitle(id),
            availability: .ready,
            authSource: defaultAuthLabel(for: id),
            endpoint: defaultEndpoint(for: id),
            models: fallbackModelOptions(for: id)
        )
    }

    // MARK: - Health, Transparency & Per-Harness Browsable Models

    public static func buildHarnessRows(health: [JSONValue], healthLoaded: Bool,
                                        catalog: JSONValue? = nil,
                                        snapshot: HomeChiefSnapshot? = nil) -> [HomeChiefOnboardingEngine.HarnessRow] {
        HomeChiefOnboardingEngine.primaryHarnessIDs.map { id in
            buildHarnessRow(id: id, health: health, healthLoaded: healthLoaded, catalog: catalog, snapshot: snapshot)
        }
    }

    private static func buildHarnessRow(id: String, health: [JSONValue], healthLoaded: Bool,
                                        catalog: JSONValue?, snapshot: HomeChiefSnapshot?) -> HomeChiefOnboardingEngine.HarnessRow {
        let title = HomeChiefOnboardingStrings.harnessTitle(id)
        let fallbackEndpoint = defaultEndpoint(for: id)
        let row = health.first(where: { $0["id"]?.stringValue == id })
            ?? (id == ChiefBackend.claude.id ? health.first(where: { ($0["id"]?.stringValue ?? "").hasPrefix("claude") }) : nil)
        let models = buildModelOptions(for: id, catalog: catalog, snapshot: snapshot)

        guard let row else {
            return HomeChiefOnboardingEngine.HarnessRow(
                id: id,
                title: title,
                availability: healthLoaded ? .notInstalled : .checking,
                authSource: healthLoaded ? notInstalledSubtitle(for: id) : "Checking…",
                endpoint: fallbackEndpoint,
                models: models
            )
        }

        let installed = row["path"]?.stringValue.map { !$0.isEmpty } ?? false
        let version = row["version"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let auth = row["auth"]?.stringValue ?? "unknown"
        let problem = row["problem"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let rawAuthSource = row["authSource"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let rawEndpoint = row["endpoint"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let login = row["login"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }

        let availability: HomeChiefOnboardingEngine.Availability
        if !installed {
            availability = .notInstalled
        } else if auth == "signedOut" {
            availability = .notSignedIn
        } else if auth == "expired" {
            availability = .expired
        } else if problem != nil {
            availability = .notInstalled
        } else {
            availability = .ready
        }

        let authSource: String
        if !installed {
            authSource = notInstalledSubtitle(for: id)
        } else if let rawAuthSource {
            authSource = rawAuthSource
        } else if auth == "signedOut" {
            authSource = "Not signed in"
        } else if auth == "expired" {
            authSource = "Sign-in expired"
        } else {
            authSource = defaultAuthLabel(for: id)
        }

        return HomeChiefOnboardingEngine.HarnessRow(
            id: id,
            title: title,
            availability: availability,
            version: version,
            authSource: authSource,
            endpoint: rawEndpoint ?? fallbackEndpoint,
            loginCommand: login,
            models: models
        )
    }

    private static func buildParticleRow(health: [JSONValue], healthLoaded: Bool, cmuxSignedIn: Bool) -> HomeChiefOnboardingEngine.HarnessRow {
        let row = health.first(where: { $0["id"]?.stringValue == HomeChiefOnboardingEngine.particle })
        let auth = row?["auth"]?.stringValue
        let rawAuthSource = row?["authSource"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let rawEndpoint = row?["endpoint"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "cmux.com/v1/inference"

        let availability: HomeChiefOnboardingEngine.Availability
        if auth == "expired" {
            availability = .expired
        } else if auth == "signedOut" || (!cmuxSignedIn && auth != "signedIn") {
            availability = .notSignedIn
        } else if !healthLoaded && !cmuxSignedIn {
            availability = .checking
        } else {
            availability = .ready
        }

        let authSource: String
        if let rawAuthSource, availability.isReady {
            authSource = rawAuthSource
        } else if availability == .expired {
            authSource = "cmux sign-in expired"
        } else if availability == .notSignedIn {
            authSource = "Sign in to cmux"
        } else {
            authSource = "cmux account (Free, Non-ZDR)"
        }

        return HomeChiefOnboardingEngine.HarnessRow(
            id: HomeChiefOnboardingEngine.particle,
            title: HomeChiefOnboardingStrings.particleOfferTitle,
            availability: availability,
            authSource: authSource,
            endpoint: rawEndpoint,
            isFreeFallback: true,
            models: [HomeChiefOnboardingEngine.ModelOption(value: nil, title: HomeChiefOnboardingStrings.particleOfferTitle)]
        )
    }

    private static func buildModelOptions(for harnessID: String, catalog: JSONValue?,
                                          snapshot: HomeChiefSnapshot?) -> [HomeChiefOnboardingEngine.ModelOption] {
        let rawModels = availableModels(for: harnessID, catalog: catalog, snapshot: snapshot)
        guard !rawModels.isEmpty else {
            return fallbackModelOptions(for: harnessID)
        }
        var seen = Set<String>()
        var options: [HomeChiefOnboardingEngine.ModelOption] = []
        for model in rawModels {
            guard model.id != "default", seen.insert(model.id).inserted else { continue }
            let rawEfforts = (model.efforts ?? []).map { HomeChiefOnboardingEngine.Item(value: $0, title: effortDisplayTitle($0)) }
            let cleanEfforts = Self.named(rawEfforts)
            let displayName = model.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = displayName.isEmpty || displayName == model.id ? friendlyModelTitle(for: model.id) : displayName
            let resolvedDefault = resolveEffort(explicit: nil, effective: nil, modelDefault: model.defaultEffort,
                                                harnessID: harnessID, efforts: cleanEfforts)
            options.append(HomeChiefOnboardingEngine.ModelOption(
                value: model.id,
                title: title,
                efforts: cleanEfforts,
                defaultEffort: resolvedDefault
            ))
        }
        return options.isEmpty ? fallbackModelOptions(for: harnessID) : options
    }

    private static func fallbackModelOptions(for harnessID: String) -> [HomeChiefOnboardingEngine.ModelOption] {
        let standardEfforts: [HomeChiefOnboardingEngine.Item] = [
            .init(value: "low", title: "Low"),
            .init(value: "medium", title: "Medium"),
            .init(value: "high", title: "High"),
        ]
        switch harnessID {
        case ChiefBackend.claude.id:
            return [
                .init(value: "claude-opus-5-5", title: "Claude Opus 5.5", efforts: standardEfforts + [.init(value: "max", title: "Max")], defaultEffort: "high"),
                .init(value: "claude-sonnet-5-5", title: "Claude Sonnet 5.5", efforts: standardEfforts, defaultEffort: "medium"),
            ]
        case HomeChiefOnboardingEngine.antigravity:
            return [
                .init(value: "gemini-4-neon", title: "Gemini 4 Neon", efforts: standardEfforts + [.init(value: "xhigh", title: "Extra High")], defaultEffort: "medium"),
                .init(value: "gemini-4-flash", title: "Gemini 4 Flash", efforts: [.init(value: "low", title: "Low"), .init(value: "medium", title: "Medium")], defaultEffort: "medium"),
            ]
        case ChiefBackend.codex.id:
            return [
                .init(value: "gpt-6.2-sol", title: "GPT-6.2 Sol", efforts: standardEfforts + [.init(value: "xhigh", title: "Extra High")], defaultEffort: "medium"),
                .init(value: "gpt-6.1-sol", title: "GPT-6.1 Sol", efforts: standardEfforts, defaultEffort: "medium"),
            ]
        default:
            return [.init(value: nil, title: HomeChiefOnboardingStrings.particleOfferTitle)]
        }
    }

    private static func effortDisplayTitle(_ raw: String) -> String {
        switch raw.lowercased() {
        case "low": "Low"
        case "medium": "Medium"
        case "high": "High"
        case "xhigh", "extra_high", "extra-high": "Extra High"
        case "max": "Max"
        default: raw
        }
    }

    private static func notInstalledSubtitle(for id: String) -> String {
        switch id {
        case HomeChiefOnboardingEngine.antigravity: "Install agy CLI to use Antigravity"
        case ChiefBackend.codex.id: "Install Codex CLI to use Codex"
        default: "Install Claude Code CLI to use Claude"
        }
    }

    private static func defaultAuthLabel(for id: String) -> String {
        switch id {
        case ChiefBackend.codex.id: "Codex sign-in (keychain)"
        case HomeChiefOnboardingEngine.antigravity: "Google account (agy)"
        case HomeChiefOnboardingEngine.particle: "cmux account (Free, Non-ZDR)"
        default: "Claude subscription (keychain)"
        }
    }

    public static func defaultEndpoint(for id: String) -> String {
        switch id {
        case ChiefBackend.codex.id: "chatgpt.com"
        case HomeChiefOnboardingEngine.antigravity: "antigravity.google"
        case HomeChiefOnboardingEngine.particle: "cmux.com/v1/inference"
        default: "api.anthropic.com"
        }
    }

    private static func friendlyModelTitle(for id: String) -> String {
        switch id {
        case "claude-opus-5-5": "Claude Opus 5.5"
        case "claude-sonnet-5-5": "Claude Sonnet 5.5"
        case "claude-haiku-5-5": "Claude Haiku 5.5"
        case "gemini-4-neon-medium": "Gemini 4 Neon"
        case "gemini-4-neon": "Gemini 4 Neon"
        case "gemini-4-flash": "Gemini 4 Flash"
        case "gpt-6.2-sol": "GPT-6.2 Sol"
        case "gpt-6.1-sol": "GPT-6.1 Sol"
        default: id.chiefModelName
        }
    }

    // MARK: - Catalog & Snapshot Projection

    private static func availableModels(for harnessID: String, catalog: JSONValue?,
                                        snapshot: HomeChiefSnapshot?) -> [ChiefEngineReport.Model] {
        let fromCatalog = catalogModels(harnessID, catalog: catalog)
        if !fromCatalog.isEmpty { return fromCatalog }
        if let snapshot,
           HomeChiefOnboardingEngine.canonicalID(for: snapshot.harness ?? snapshot.effective?.harness ?? "") == harnessID,
           !snapshot.models.isEmpty {
            return snapshot.models
        }
        return []
    }

    private static func preferredEffort(for harnessID: String) -> String? {
        HomeChiefOnboardingEngine.autoPickPriority.first(where: { $0.harnessID == harnessID })?.preferredEffort
    }

    private static func inferredEffortTitle(fromModelID modelID: String?) -> String? {
        guard let modelID else { return nil }
        let lower = modelID.lowercased()
        if lower.hasSuffix("-xhigh") { return "Extra High" }
        if lower.hasSuffix("-high") { return "High" }
        if lower.hasSuffix("-medium") { return "Medium" }
        if lower.hasSuffix("-low") { return "Low" }
        return nil
    }

    static func resolveEffort(explicit: String?, effective: String?, modelDefault: String?,
                              harnessID: String = ChiefBackend.claude.id,
                              efforts: [HomeChiefOnboardingEngine.Item]) -> String? {
        let valid = Set(efforts.compactMap(\.value))
        guard !valid.isEmpty else { return nil }
        let harnessDefault = preferredEffort(for: harnessID)
        for candidate in [explicit, effective, modelDefault, harnessDefault, "medium", "high"] {
            if let candidate, valid.contains(candidate) { return candidate }
        }
        return efforts.first?.value
    }

    static func resolvedModelRow(for id: String?, in models: [ChiefEngineReport.Model]) -> ChiefEngineReport.Model? {
        guard let id, !id.isEmpty, id != "default" else { return models.first }
        return models.first { $0.id == id }
            ?? models.first { $0.aliases?.contains(id) == true }
            ?? models.first { $0.resolvedModel == id }
            ?? models.first
    }

    static func view(of snapshot: HomeChiefSnapshot, harness: String?, running: String?, model: String?, effort: String?,
                     catalog: JSONValue?) -> HomeChiefSnapshot {
        var view = snapshot
        view.model = model
        view.effort = effort
        let targetHarness = harness ?? ChiefBackend.claude.id
        let useCatalog = targetHarness != running || snapshot.models.isEmpty
        if useCatalog {
            let models = catalogModels(targetHarness, catalog: catalog)
            view.harness = targetHarness
            view.models = models
            view.speeds = []
            let defaultModelID = catalogDefaultModel(targetHarness, catalog: catalog, models: models)
            let activeRow = resolvedModelRow(for: model ?? defaultModelID, in: models)
            view.efforts = activeRow?.efforts ?? models.first(where: { $0.efforts?.isEmpty == false })?.efforts ?? []
            view.effective = ChiefEngineReport.Engine(
                harness: targetHarness,
                model: defaultModelID,
                effort: activeRow?.defaultEffort
            )
            return view
        }
        var effective = view.effective ?? ChiefEngineReport.Engine(harness: targetHarness)
        if effective.model == nil || effective.model == "default" {
            effective.model = catalogDefaultModel(targetHarness, catalog: catalog, models: view.models)
                ?? view.models.first(where: { $0.id == "default" })?.resolvedModel
                ?? view.models.first(where: { $0.id != "default" })?.id
        }
        if effective.effort == nil || effective.effort == "default" {
            let activeRow = resolvedModelRow(for: model ?? effective.model, in: view.models)
            effective.effort = activeRow?.defaultEffort
        }
        view.effective = effective
        return view
    }

    static func efforts(of value: String?, harness: String?, catalog: JSONValue?, shown: HomeChiefSnapshot?) -> [String] {
        let base = shown ?? HomeChiefSnapshot(harness: nil, model: nil, effort: nil, avatar: nil, turns: [])
        let running = shown.flatMap { HomeChiefOnboardingEngine.canonicalID(for: $0.harness ?? $0.effective?.harness ?? ChiefBackend.claude.id) }
        let titles = HomeChiefEngineTitles(view(of: base, harness: harness, running: running, model: value, effort: nil, catalog: catalog))
        return titles.namedEfforts.map(\.value)
    }

    static func named(_ efforts: [HomeChiefOnboardingEngine.Item]) -> [HomeChiefOnboardingEngine.Item] {
        let named = efforts.filter { $0.title != $0.value }
        return named.isEmpty ? efforts : named
    }

    static func catalogModels(_ harness: String, catalog: JSONValue?) -> [ChiefEngineReport.Model] {
        guard let entry = catalogEntry(harness, catalog: catalog),
              let rows = entry["models"]?.arrayValue else { return [] }
        let decoder = JSONDecoder()
        let models = rows.compactMap { row -> ChiefEngineReport.Model? in
            guard row["unavailable"] == nil, let id = row["id"]?.stringValue, id != "default" else { return nil }
            if let data = try? JSONEncoder().encode(row), let model = try? decoder.decode(ChiefEngineReport.Model.self, from: data) {
                return model
            }
            let efforts = row["efforts"]?.arrayValue?.compactMap(\.stringValue)
            let defaultEffort = row["defaultEffort"]?.stringValue ?? row["default_effort"]?.stringValue
            let aliases = row["aliases"]?.arrayValue?.compactMap(\.stringValue)
            return ChiefEngineReport.Model(
                id: id,
                name: row["name"]?.stringValue ?? id,
                efforts: efforts,
                defaultEffort: defaultEffort,
                aliases: aliases,
                resolvedModel: row["resolvedModel"]?.stringValue
            )
        }
        let top = entry["topModels"]?.arrayValue?.compactMap(\.stringValue) ?? []
        guard !top.isEmpty else { return models }
        let rank = Dictionary(top.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return models.sorted { (rank[$0.id] ?? Int.max) < (rank[$1.id] ?? Int.max) }
    }

    static func catalogDefaultModel(_ harness: String, catalog: JSONValue?, models: [ChiefEngineReport.Model]) -> String? {
        if let entry = catalogEntry(harness, catalog: catalog) {
            if let rows = entry["models"]?.arrayValue,
               let defRow = rows.first(where: { $0["id"]?.stringValue == "default" }),
               let resolved = defRow["resolvedModel"]?.stringValue, !resolved.isEmpty, resolved != "default" {
                return resolved
            }
            if let curatedDefault = entry["catalog"]?["defaultModel"]?.stringValue, !curatedDefault.isEmpty, curatedDefault != "default" {
                return curatedDefault
            }
        }
        return models.first(where: { $0.id != "default" })?.id
    }

    private static func catalogEntry(_ harness: String, catalog: JSONValue?) -> JSONValue? {
        guard let entries = catalog?["harnesses"]?.arrayValue else { return nil }
        return entries.first(where: { $0["harness"]?.stringValue == harness })
    }

    // MARK: - DEV Simulator Fixtures (Never Mutate Real Config)

    private struct SimulationFixture {
        let health: [JSONValue]
        let catalog: JSONValue
        let snapshot: HomeChiefSnapshot
        let cmuxSignedIn: Bool
    }

    private static func simulationFixture(for scenario: HomeChiefOnboardingEngine.SimulationScenario) -> SimulationFixture {
        let catalog: JSONValue = .object([
            "harnesses": .array([
                .object([
                    "harness": .string("claude"),
                    "models": .array([
                        .object(["id": .string("claude-opus-5-5"), "name": .string("Claude Opus 5.5"), "efforts": .array([.string("low"), .string("medium"), .string("high"), .string("max")]), "defaultEffort": .string("high")]),
                        .object(["id": .string("claude-sonnet-5-5"), "name": .string("Claude Sonnet 5.5"), "efforts": .array([.string("low"), .string("medium"), .string("high")]), "defaultEffort": .string("medium")]),
                        .object(["id": .string("claude-haiku-5-5"), "name": .string("Claude Haiku 5.5"), "efforts": .array([.string("low"), .string("medium")]), "defaultEffort": .string("low")]),
                    ]),
                ]),
                .object([
                    "harness": .string("antigravity"),
                    "models": .array([
                        .object(["id": .string("gemini-4-neon"), "name": .string("Gemini 4 Neon"), "efforts": .array([.string("low"), .string("medium"), .string("high"), .string("xhigh")]), "defaultEffort": .string("medium")]),
                        .object(["id": .string("gemini-4-flash"), "name": .string("Gemini 4 Flash"), "efforts": .array([.string("low"), .string("medium")]), "defaultEffort": .string("medium")]),
                        .object(["id": .string("gemini-3.5-pro"), "name": .string("Gemini 3.5 Pro"), "efforts": .array([.string("low"), .string("medium"), .string("high")]), "defaultEffort": .string("high")]),
                    ]),
                ]),
                .object([
                    "harness": .string("codex"),
                    "models": .array([
                        .object(["id": .string("gpt-6.2-sol"), "name": .string("GPT-6.2 Sol"), "efforts": .array([.string("low"), .string("medium"), .string("high"), .string("xhigh")]), "defaultEffort": .string("medium")]),
                        .object(["id": .string("gpt-6.1-sol"), "name": .string("GPT-6.1 Sol"), "efforts": .array([.string("low"), .string("medium"), .string("high")]), "defaultEffort": .string("medium")]),
                        .object(["id": .string("gpt-6-astra"), "name": .string("GPT-6 Astra"), "efforts": .array([.string("low"), .string("medium"), .string("high"), .string("xhigh")]), "defaultEffort": .string("high")]),
                    ]),
                ]),
            ]),
        ])

        let claudeReady: JSONValue = .object([
            "id": .string("claude"), "path": .string("/opt/homebrew/bin/claude"), "version": .string("2.1.12"),
            "auth": .string("signedIn"), "authSource": .string("Claude subscription (keychain)"), "endpoint": .string("api.anthropic.com"),
        ])
        let claudeSignedOut: JSONValue = .object([
            "id": .string("claude"), "path": .string("/opt/homebrew/bin/claude"), "version": .string("2.1.12"),
            "auth": .string("signedOut"), "authSource": .string("Not signed in"), "endpoint": .string("api.anthropic.com"),
        ])
        let claudeMissing: JSONValue = .object([
            "id": .string("claude"), "auth": .string("unknown"), "endpoint": .string("api.anthropic.com"),
        ])
        let agyReady: JSONValue = .object([
            "id": .string("antigravity"), "path": .string("/usr/local/bin/agy"), "version": .string("1.4.0"),
            "auth": .string("signedIn"), "authSource": .string("Google account (agy)"), "endpoint": .string("antigravity.google"),
        ])
        let agySignedOut: JSONValue = .object([
            "id": .string("antigravity"), "path": .string("/usr/local/bin/agy"), "version": .string("1.4.0"),
            "auth": .string("signedOut"), "authSource": .string("Not signed in (agy acp --login)"), "endpoint": .string("antigravity.google"),
        ])
        let agyMissing: JSONValue = .object([
            "id": .string("antigravity"), "auth": .string("unknown"), "endpoint": .string("antigravity.google"),
        ])
        let codexReady: JSONValue = .object([
            "id": .string("codex"), "path": .string("/opt/homebrew/bin/codex"), "version": .string("0.42.0"),
            "auth": .string("signedIn"), "authSource": .string("ChatGPT sign-in (~/.codex/auth.json)"), "endpoint": .string("chatgpt.com"),
        ])
        let codexSignedOut: JSONValue = .object([
            "id": .string("codex"), "path": .string("/opt/homebrew/bin/codex"), "version": .string("0.42.0"),
            "auth": .string("signedOut"), "authSource": .string("Not signed in"), "endpoint": .string("chatgpt.com"),
        ])
        let codexMissing: JSONValue = .object([
            "id": .string("codex"), "auth": .string("unknown"), "endpoint": .string("chatgpt.com"),
        ])
        let particleReady: JSONValue = .object([
            "id": .string("cmux"), "path": .string("/Applications/cmux.app"),
            "auth": .string("signedIn"), "authSource": .string("cmux account (Free, Non-ZDR)"), "endpoint": .string("cmux.com/v1/inference"),
        ])

        let health: [JSONValue] = switch scenario {
        case .live, .checking, .claudeReady:
            [claudeReady, agySignedOut, codexReady, particleReady]
        case .antigravityOnly:
            [claudeMissing, agyReady, codexReady, particleReady]
        case .codexOnly:
            [claudeMissing, agyMissing, codexReady, particleReady]
        case .cleanMacNothingInstalled:
            [claudeMissing, agyMissing, codexMissing, particleReady]
        case .cleanMacSignedOut:
            [claudeSignedOut, agySignedOut, codexSignedOut, particleReady]
        }

        return SimulationFixture(
            health: health,
            catalog: catalog,
            snapshot: HomeChiefSnapshot(harness: nil, model: nil, effort: nil, avatar: nil, turns: []),
            cmuxSignedIn: true
        )
    }
}
