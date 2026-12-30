import AppKit
@testable import CmuxNextDaemon
import CmuxNextHomeModel
import CmuxNextPageContract
@testable import CmuxNextHomeEngine
import Testing

/// Lucas 2026-12-08: "get rid of default ... default = opus 5.5 so we display 5.5 and don't show
/// "default" anywhere, same with effort". While the Chief chose no model or effort, the pickers
/// select the row of what runs (Opus 5.5, Medium) with no "Default" item; picking that row writes
/// nothing, so the Chief keeps following the harness's default; Speed reads Standard, not Default.
///
/// The rows come from the linked rules (`chief_settings.engineTitles`, `popupItems`). A pinned FFI
/// older than the standing rows keeps the "Default (…)" item, so each test checks the path the
/// linked FFI takes.
@MainActor @Suite struct HomeChiefSettingsStandingTests {
    @Test func thePickersShowWhatRunsWithNoDefaultItem() async {
        let (_, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        let view = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory, source: UnsetChief(writes: continuation))
        await view.refresh().value
        let titles = HomeChiefEngineTitles(UnsetChief.start)
        guard titles.standingModel != nil else {
            // A pinned FFI from before the standing rows: Default heads the lists, as before.
            #expect(view.model.selectedItem?.representedObject == nil)
            #expect(view.model.selectedItem?.title == HomeEngineStrings.automaticModel)
            return
        }
        #expect(titles.standingModel == "claude-opus-5-5")
        #expect(titles.standingEffort == "medium")
        for picker in [view.model, view.effort] {
            #expect(picker.itemArray.allSatisfy { $0.representedObject is String }, "no Default item")
            #expect(!picker.itemArray.contains { $0.title.contains(HomeEngineStrings.defaultValue) })
        }
        #expect(view.model.selectedItem?.representedObject as? String == "claude-opus-5-5")
        #expect(view.model.selectedItem?.title == "Opus 5.5")
        #expect(view.effort.selectedItem?.representedObject as? String == "medium")
        #expect(view.effort.selectedItem?.title == HomeEngineStrings.effortTitle("medium"))
        // Speed has no Default either: Standard (the brain's "default" speed) and Fast.
        #expect(view.speed.itemArray.map(\.title) == [HomeEngineStrings.speedStandard, HomeEngineStrings.speedFast])
        #expect(view.speed.selectedItem?.representedObject == nil)
    }

    @Test func theLiveModelWinsOverTheCatalogAndAnUnresolvedModelIsNotOpus() async {
        let (_, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        let view = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory, source: UnsetChief(writes: continuation))
        await view.refresh().value
        var snapshot = UnsetChief.start
        snapshot.effective?.model = "claude-sonnet-5-5"
        view.show(snapshot)
        #expect(view.model.selectedItem?.title == "Sonnet 5.5")
        snapshot.effective?.model = "default"
        snapshot.models[0].resolvedModel = "claude-sonnet-5-5"
        view.show(snapshot)
        #expect(view.model.selectedItem?.title == "Sonnet 5.5")
        snapshot.effective?.model = nil
        snapshot.models.removeAll { $0.id == "default" }
        view.show(snapshot)
        #expect(view.model.selectedItem?.title == HomeEngineStrings.automaticModel)
        #expect(view.model.itemArray.contains { $0.title == "Opus 5.5" })
    }

    @Test func aReportedDefaultSelectsTheReleaseAlias() {
        var snapshot = HomeChiefModelMenuTests.snapshot()
        snapshot.effective?.model = "default"
        snapshot.models[0].resolvedModel = "claude-sonnet-5-5"
        let titles = HomeChiefEngineTitles(snapshot)
        #expect(titles.standingModel == "sonnet")
        #expect(!titles.models.contains { $0.value == "claude-sonnet-5-5" })
    }

    @Test func aLiveAutomaticChoiceClearsAnOlderExplicitModel() throws {
        var snapshot = UnsetChief.start
        snapshot.model = "claude-opus-5-5"
        let report = try JSONDecoder().decode(ChiefEngineReport.self, from: Data(#"""
        {"engine":{"harness":"claude","model":"claude-sonnet-5-5"},"choice":{"harness":"claude"}}
        """#.utf8))
        let current = snapshot.offering(report)
        #expect(current.model == nil)
        #expect(current.effective?.model == "claude-sonnet-5-5")
        #expect(HomeChiefEngineTitles(current).standingModel == "claude-sonnet-5-5")
    }

    @Test func pickingTheRowThatRunsWritesNothingAndAnotherWritesIt() async throws {
        let (writes, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        let view = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory, source: UnsetChief(writes: continuation))
        await view.refresh().value
        guard HomeChiefEngineTitles(UnsetChief.start).standingModel != nil else { return }
        var received = writes.makeAsyncIterator()
        // Opus 5.5 and Medium again: the Chief keeps following the default, so nothing is written.
        view.picked(view.model)
        view.picked(view.effort)
        // Sonnet is a choice: it is written (the first write the brain sees).
        let sonnet = try #require(view.model.itemArray.firstIndex { $0.representedObject as? String == "claude-sonnet-5-5" })
        view.model.selectItem(at: sonnet)
        view.picked(view.model)
        let write = try #require(await received.next())
        #expect(write["model"] == .some("claude-sonnet-5-5"))
        // High is a choice too.
        let high = try #require(view.effort.itemArray.firstIndex { $0.representedObject as? String == "high" })
        view.effort.selectItem(at: high)
        view.picked(view.effort)
        let expected: [String: String?] = ["effort": "high"]
        #expect(await received.next() == expected)
    }

    @Test func aQuickReturnToTheOriginalModelIsSaved() async throws {
        let (writes, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        let view = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory, source: UnsetChief(writes: continuation))
        await view.refresh().value
        for model in ["claude-sonnet-5-5", "claude-opus-5-5"] {
            let index = try #require(view.model.itemArray.firstIndex { $0.representedObject as? String == model })
            view.model.selectItem(at: index)
            view.picked(view.model)
        }
        await view.engineWrite?.value
        continuation.finish()
        var models: [String] = []
        for await fields in writes {
            if let model = fields["model"] ?? nil { models.append(model) }
        }
        #expect(models == ["claude-sonnet-5-5", "claude-opus-5-5"])
    }

    @Test func aRefusedSecondPickRestoresTheFirstAcceptedModel() async {
        let (_, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        let view = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory, source: UnsetChief(writes: continuation))
        await view.refresh().value
        var changes = 0
        view.onEngineChanged = { changes += 1 }
        view.pickModel("claude-sonnet-5-5")
        await view.pickModel("refused").value
        #expect(changes == 1)
        #expect(view.model.selectedItem?.representedObject as? String == "claude-sonnet-5-5")
        #expect(view.changeFailed)
    }

    @Test func onlyTheRowThatRunsOfAnUnchosenFieldIsStanding() {
        var shown = UnsetChief.start
        let titles = HomeChiefEngineTitles(shown)
        guard let model = titles.standingModel, let effort = titles.standingEffort else { return }
        #expect(titles.isStanding(model, of: "model", shown: shown))
        #expect(titles.isStanding(effort, of: "effort", shown: shown))
        #expect(!titles.isStanding("claude-sonnet-5-5", of: "model", shown: shown))
        #expect(!titles.isStanding(nil, of: "model", shown: shown))
        #expect(!titles.isStanding(model, of: nil, shown: shown), "the harness has no standing row")
        // A chosen field has none: picking Opus 5.5 over a chosen Sonnet writes Opus 5.5.
        shown.model = "claude-sonnet-5-5"
        shown.effort = "high"
        let chosen = HomeChiefEngineTitles(shown)
        #expect(chosen.standingModel == nil && chosen.standingEffort == nil)
        #expect(!chosen.isStanding("claude-opus-5-5", of: "model", shown: shown))
    }

    /// A chosen model shows as chosen, and the list still has no Default item to go back with: the
    /// default's own row is how a person picks it.
    @Test func aChosenModelShowsAsChosen() async {
        let (_, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        var start = UnsetChief.start
        start.model = "claude-sonnet-5-5"
        let view = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory,
                                         source: UnsetChief(writes: continuation, start: start))
        await view.refresh().value
        #expect(view.model.selectedItem?.representedObject as? String == "claude-sonnet-5-5")
        guard HomeChiefEngineTitles(start).standingEffort != nil else { return }
        #expect(view.model.itemArray.allSatisfy { $0.representedObject is String })
    }

    /// A brain still starting lists no models: the rows take this Mac's catalog for the harness, so they name
    /// Opus 5.5 and Medium, not "Default", in the seconds before the brain answers.
    @Test func aStartingBrainShowsThisMacsCatalog() throws {
        let catalog = try JSONDecoder().decode(CmuxNextDaemon.JSONValue.self, from: Data(#"""
        {"harnesses": [{"harness": "claude", "models": [
          {"id": "default", "name": "Default", "resolvedModel": "claude-opus-5-5"},
          {"id": "claude-fable-5-2", "name": "Claude Fable 5.2", "family": "Fable", "shortName": "Fable 5.2", "efforts": ["low", "medium", "high"]},
          {"id": "claude-opus-5-5", "name": "Claude Opus 5.5", "family": "Opus", "shortName": "Opus 5.5", "efforts": ["low", "medium", "high"], "defaultEffort": "medium"}
        ]}]}
        """#.utf8))
        let starting = HomeChiefSnapshot(harness: "claude", model: nil, effort: nil, avatar: nil, turns: [])
        let listed = HomeChiefEngineTitles.listing(starting, catalog: catalog)
        #expect(listed.models.map(\.id) == ["default", "claude-fable-5-2", "claude-opus-5-5"])
        #expect(listed.efforts == ["low", "medium", "high"])
        // The brain's own lists win once it answers.
        #expect(HomeChiefEngineTitles.listing(UnsetChief.start, catalog: catalog).models.map(\.id) == UnsetChief.start.models.map(\.id))
        #expect(HomeChiefEngineTitles.listing(starting, catalog: nil).models.isEmpty)
        // The app's catalog comes as the settings JSON type: the same value, case by case.
        let settings: CmuxNextPageContract.JSONValue = ["a": [1, "b", true, nil]]
        #expect(HomeChiefEngineTitles.daemonJSON(settings) == .object(["a": .array([.number(1), .string("b"), .bool(true), .null])]))
        let titles = HomeChiefEngineTitles(listed)
        guard titles.standingModel != nil else { return }
        #expect(titles.standingModel == "claude-opus-5-5", "the default's resolved model, not the first row")
        #expect(titles.standingEffort == "medium")
    }
}

/// A brain on Claude Code with no model or effort chosen: Claude Code's default runs Opus 5.5 at Medium.
private struct UnsetChief: HomeChiefEngineSource {
    let writes: AsyncStream<[String: String?]>.Continuation
    var start = UnsetChief.start
    var isLocal: Bool { true }
    var place: String? { nil }

    static var start: HomeChiefSnapshot {
        var snapshot = HomeChiefSnapshot(harness: nil, model: nil, effort: nil, avatar: nil, turns: [])
        snapshot.models = [
            ChiefEngineReport.Model(id: "default", name: "Default (recommended)", resolvedModel: "claude-opus-5-5"),
            ChiefEngineReport.Model(id: "claude-opus-5-5", name: "Claude Opus 5.5", family: "Opus", provider: "anthropic",
                                    shortName: "Opus 5.5", efforts: ["low", "medium", "high"], defaultEffort: "medium", fast: true),
            ChiefEngineReport.Model(id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5", family: "Sonnet", provider: "anthropic",
                                    shortName: "Sonnet 5.5", efforts: ["low", "medium", "high"], defaultEffort: "medium"),
        ]
        snapshot.efforts = ["low", "medium", "high"]
        snapshot.speeds = ["default", "fast"]
        snapshot.effective = ChiefEngineReport.Engine(harness: "claude", model: nil, effort: "medium")
        return snapshot
    }

    func read() async throws(HomeChiefEngineError) -> HomeChiefSnapshot { start }

    func set(_ fields: [String: String?]) async throws(HomeChiefEngineError) -> HomeChiefSnapshot {
        writes.yield(fields)
        var accepted = start
        if let model = fields["model"] {
            if model == "refused" { throw .refused(reason: "invalid_model", message: "refused") }
            accepted.model = model
        }
        return accepted
    }
}
