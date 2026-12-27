import AppKit
@testable import CmuxNextDaemon
import CmuxNextHomeModel
import CmuxNextPageContract
@testable import CmuxNextHomeEngine
import Testing

/// The Chief Settings pickers write the brain's engine. A harness pick starts
/// the new harness on its own model and effort (another harness's model would
/// not run), as the Chief editor in Home and Settings does; a pick the brain
/// refuses shows what the brain still runs, not the refused value.
@MainActor @Suite struct HomeChiefSettingsPickTests {
    @Test func theMemoryMenuWritesAndClearsJustTheSummaryRoute() async throws {
        let (writes, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        let view = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory, source: RecordingChief(writes: continuation))
        await view.refresh().value
        #expect(view.compactor.superview?.isHidden == true)
        var snapshot = RecordingChief.start
        let kimi = ChiefEngineReport.Compactor(harness: "pi", model: "morph-ultra/morph-kimik31", name: "Kimi K3.1")
        snapshot.compactors = [kimi, .init(harness: "codex", name: "Codex")]
        view.show(snapshot)
        #expect(view.compactor.superview?.isHidden == false)
        #expect(view.compactor.indexOfSelectedItem == 0)
        view.compactor.selectItem(at: 1)
        let first = try #require(view.pickCompactor())
        await first.value
        var received = writes.makeAsyncIterator()
        let offer = await received.next()
        let expected: [String: String?] = ["compactor_harness": "pi", "compactor_model": kimi.model, "compactor_speed": nil]
        #expect(offer == expected)
        snapshot.compactorHarness = kimi.harness
        snapshot.compactorModel = kimi.model
        view.show(snapshot)
        #expect(view.compactor.selectedItem?.representedObject as? ChiefEngineReport.Compactor == kimi)
        view.compactor.selectItem(at: 0)
        let reset = try #require(view.pickCompactor())
        await reset.value
        let cleared = await received.next()
        let automatic: [String: String?] = ["compactor_harness": nil, "compactor_model": nil, "compactor_speed": nil]
        #expect(cleared == automatic)
        #expect(view.shownEngine?.model == snapshot.model)
    }

    @Test(arguments: [false, true])
    func aColdSummaryPickGetsTheAgentsModelsWithoutAnotherSummaryWrite(changingEffort: Bool) async throws {
        let (writes, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        var cold = RecordingChief.start
        cold.compactorHarness = "pi"
        var pi = ChiefEngineReport.Compactor(harness: "pi", name: "Pi")
        pi.catalogPending = true
        cold.compactors = [pi, .init(harness: "pi", model: "direct:morph-ultra/morph-kimik31", name: "API")]
        var ready = cold
        ready.compactors[0].catalogPending = nil
        ready.compactors.append(.init(harness: "pi", model: "provider/worker", name: "Worker"))
        ready.model = "unrelated"
        let source = RecordingChief(writes: continuation, accepted: cold, refreshed: ready)
        let view = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory, source: source)
        var initial = cold
        initial.compactorHarness = nil
        view.show(initial)
        view.compactor.selectItem(at: 1)
        let write = try #require(view.pickCompactor())
        let effort = changingEffort ? view.pick("effort", "low") : nil
        await write.value
        await effort?.value
        #expect(view.engineWrite == nil)
        await view.summaryRead?.value
        #expect(view.compactor.itemTitles.contains("Worker"))
        #expect(view.compactor.title == "Pi")
        #expect(view.shownEngine?.model == cold.model)
        continuation.finish()
        var received = writes.makeAsyncIterator()
        let first = await received.next()
        if changingEffort {
            let second = await received.next()
            #expect(second == ["effort": "low"])
        }
        let extra = await received.next()
        #expect(first?["compactor_harness"] == "pi")
        #expect(extra == nil)
    }

    @Test func closingTheCardCancelsThePendingSummaryCatalog() async throws {
        let (_, writes) = AsyncStream.makeStream(of: [String: String?].self)
        var cold = RecordingChief.start
        cold.compactorHarness = "opencode"
        var option = ChiefEngineReport.Compactor(harness: "opencode", name: "OpenCode")
        option.catalogPending = true
        cold.compactors = [option]
        var ready = cold
        ready.compactors[0].catalogPending = nil
        let source = RecordingChief(writes: writes, accepted: cold, refreshed: ready)
        let view = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory, source: source)
        await view.pick("compactor_harness", "opencode").value
        let pending = try #require(view.summaryRead)
        view.cardClosed()
        await pending.value
        #expect(pending.isCancelled)
        #expect(!view.pendingSummaryRead)
        #expect(view.shownEngine?.compactors.first?.catalogPending == true)
    }

    @Test func aRefusedMemoryPickRestoresThePreviousRoute() async throws {
        let (_, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        let view = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory,
                                         source: RecordingChief(writes: continuation, refuses: true))
        await view.refresh().value
        var snapshot = RecordingChief.start
        snapshot.compactors = [.init(harness: "codex", name: "Codex")]
        snapshot.compactorHarness = "claude"
        snapshot.compactorModel = "saved-model"
        view.show(snapshot)
        #expect(view.compactor.title.contains("saved-model"))
        view.compactor.selectItem(at: 1)
        let write = try #require(view.pickCompactor())
        await write.value
        #expect(view.compactor.title.contains("saved-model"))
    }

    @Test func aNewHarnessStartsOnItsOwnModelAndEffort() async throws {
        let (writes, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        let view = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory, source: RecordingChief(writes: continuation))
        await view.refresh().value
        let codex = try #require(view.harness.itemArray.firstIndex { $0.representedObject as? String == ChiefBackend.codex.id })
        view.harness.selectItem(at: codex)
        view.picked(view.harness)
        var received = writes.makeAsyncIterator()
        let write = await received.next()
        let expected: [String: String?] = ["harness": "codex", "model": nil, "effort": nil, "speed": nil]
        #expect(write == expected)
    }

    @Test func aRefusedPickShowsWhatTheBrainStillRuns() async throws {
        let (_, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        let view = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory,
                                         source: RecordingChief(writes: continuation, refuses: true))
        await view.refresh().value
        #expect(view.effort.selectedItem?.representedObject as? String == "high")
        let low = try #require(view.effort.itemArray.firstIndex { $0.representedObject as? String == "low" })
        // The person picks Low; the brain refuses it.
        view.effort.selectItem(at: low)
        await view.pick("effort", "low").value
        #expect(view.effort.selectedItem?.representedObject as? String == "high")
    }

    /// The Harness popup reads this Mac's acpmux harnesses at each refresh (a harness added to
    /// acpmux shows the next time the card opens) for a Chief whose brain runs here, as Settings >
    /// Chief's Backend menu lists them: every harness the model picker lists that a Chief can run
    /// on, with no Settings > Models connection needed (#79893), then Connect other models….
    @Test func theHarnessPopupIsSettingsBackendMenu() async throws {
        let (_, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        let view = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory, source: RecordingChief(writes: continuation))
        let listed: CmuxNextPageContract.JSONValue = ["defaultHarness": "claude", "harnesses": [
            "claude": ["family": "claude"], "codex-acp": ["family": "codex"], "gemini": ["family": "gemini"], "opencode": ["family": "opencode"],
        ]]
        view.listHarnesses = { listed }
        await view.refresh().value
        var offered = view.harness.itemArray.compactMap { $0.representedObject as? String }
        #expect(offered == ["claude", "gemini", "opencode", HomeChiefSettingsView.connectModels], "offered: \(offered)")
        #expect(view.harness.itemArray.dropLast().last?.isSeparatorItem == true)
        #expect(view.harness.itemArray.first?.title == "Claude Code")
        // A harness the person added to acpmux shows at the next refresh, signed in to Models or not.
        let added: CmuxNextPageContract.JSONValue = ["defaultHarness": "claude", "harnesses": [
            "claude": ["family": "claude"], "claude-sr2": ["family": "claude", "source": "user-file"], "unii": ["family": "unii"],
        ]]
        view.listHarnesses = { added }
        await view.refresh().value
        offered = view.harness.itemArray.compactMap { $0.representedObject as? String }
        #expect(offered == ["claude", "claude-sr2", "unii", HomeChiefSettingsView.connectModels], "offered: \(offered)")
        #expect(view.harness.selectedItem?.representedObject as? String == "claude")
        // Connect other models… opens Settings > Models and keeps the harness shown.
        var connected = false
        view.onConnectModels = { connected = true }
        view.harness.selectItem(at: view.harness.numberOfItems - 1)
        view.picked(view.harness)
        #expect(connected)
        #expect(view.harness.selectedItem?.representedObject as? String == "claude")
    }

    /// Picking by name the harness Default already runs keeps the model and effort chosen for it.
    @Test func theHarnessDefaultRunsKeepsTheModelAndEffort() {
        var onDefault = HomeChiefSnapshot(harness: nil, model: "claude-opus-5-5", effort: "high", avatar: nil, turns: [])
        onDefault.effective = ChiefEngineReport.Engine(harness: "claude", model: "claude-opus-5-5", effort: "high")
        #expect(HomeChiefSettingsView.keepsHarness("claude", shown: onDefault))
        #expect(HomeChiefSettingsView.keepsHarness(nil, shown: onDefault))
        #expect(!HomeChiefSettingsView.keepsHarness("codex", shown: onDefault))
        var onClaude = onDefault
        onClaude.harness = "claude"
        #expect(HomeChiefSettingsView.keepsHarness("claude", shown: onClaude))
        // What Default would run is not known while a harness is chosen.
        #expect(!HomeChiefSettingsView.keepsHarness(nil, shown: onClaude))
        #expect(!HomeChiefSettingsView.keepsHarness("claude", shown: nil))
    }
}

/// A brain on Claude with Opus at high effort that records each write, and
/// refuses every write when `refuses` is set.
private struct RecordingChief: HomeChiefEngineSource {
    var supportsCompactor: Bool { true }
    let writes: AsyncStream<[String: String?]>.Continuation
    var refuses = false
    var accepted: HomeChiefSnapshot?
    var refreshed: HomeChiefSnapshot?
    var isLocal: Bool { true }
    var place: String? { nil }

    static var start: HomeChiefSnapshot {
        var snapshot = HomeChiefSnapshot(harness: "claude", model: "claude-opus-5-5", effort: "high", avatar: nil, turns: [])
        snapshot.efforts = ["low", "high"]
        return snapshot
    }

    func read() async throws(HomeChiefEngineError) -> HomeChiefSnapshot { refreshed ?? Self.start }

    func set(_ fields: [String: String?]) async throws(HomeChiefEngineError) -> HomeChiefSnapshot {
        writes.yield(fields)
        if refuses { throw .refused(reason: "invalid_effort", message: "refused") }
        return accepted ?? Self.start
    }
}
