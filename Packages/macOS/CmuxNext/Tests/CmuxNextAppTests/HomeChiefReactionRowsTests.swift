import AppKit
@testable import CmuxNextDaemon
import CmuxNextHome
@testable import CmuxNextHomeEngine
import Testing

/// The Chief Settings card's Reactions rows (a416): whether a tapback can wake this Chief, and the
/// classifier's harness, model and prompt. Each shows what the brain resolved (the person's cmux.json,
/// else the built-in), with no "Default" item or "Default (…)" placeholder (Lucas 2026-12-08), and a
/// value of this Chief's own shows as chosen. A change goes out as one `chief.engine.set` field through
/// the rows' `onPick`. The V3 popover keeps the rows unmounted and unwired (#77080), so the pick and
/// disclosure tests drive the rows themselves and record `onPick` synchronously: a missing write is a
/// failed expectation at once, never an `await` on a stream nothing feeds (the 180 s hang it replaced).
@MainActor @Suite struct HomeChiefReactionRowsTests {
    nonisolated static var resolved: ChiefEngineReport.Engine {
        var engine = ChiefEngineReport.Engine(harness: "claude", model: "claude-opus-5-5", effort: "high")
        engine.classifierHarness = "claude"
        engine.classifierModel = "claude-haiku-5-5"
        engine.classifierPrompt = ""
        engine.reactionsCanWake = true
        return engine
    }

    @Test func theRowsShowTheDefaultsTheBrainResolved() async {
        let (_, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        let view = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory,
                                         source: ReactingChief(writes: continuation, own: nil))
        await view.refresh().value
        let rows = view.reactionRows
        #expect(rows.canWake.itemArray.map(\.title) == [HomeEngineStrings.reactionsOn, HomeEngineStrings.reactionsOff], "no Default item")
        #expect(rows.canWake.selectedItem?.representedObject as? String == "true", "no value of its own: what runs, On")
        #expect(rows.standingWake == "true")
        #expect(rows.model.stringValue == "")
        #expect(rows.model.placeholderString == "claude-haiku-5-5", "the placeholder is the model that runs")
        #expect(rows.harness.placeholderString == "claude")
        #expect(rows.prompt.placeholderString == HomeEngineStrings.reactionPromptBuiltIn)
    }

    @Test func aValueOfItsOwnShowsAsChosen() async {
        let (_, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        let view = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory,
                                         source: ReactingChief(writes: continuation, own: "claude-sonnet-5-5"))
        await view.refresh().value
        #expect(view.reactionRows.model.stringValue == "claude-sonnet-5-5")
        #expect(view.reactionRows.canWake.selectedItem?.representedObject as? String == "false")
        #expect(view.reactionRows.standingWake == nil, "a value of its own has no standing value")
    }

    /// No classifier harness resolved: the placeholder names the Claude route, not "Default (…)".
    @Test func anUnresolvedHarnessNamesTheClaudeRoute() async {
        let (_, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        var source = ReactingChief(writes: continuation, own: nil)
        source.harness = nil
        let view = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory, source: source)
        await view.refresh().value
        #expect(view.reactionRows.harness.placeholderString == HomeEngineStrings.reactionHarnessClaudeRoute)
    }

    /// The rows as the card fills them from `source`, their writes recorded in `picks`.
    private static func rows(_ source: ReactingChief) async -> (HomeChiefReactionRows, ReactionPicks) {
        let view = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory, source: source)
        await view.refresh().value
        let picks = ReactionPicks()
        view.reactionRows.onPick = { picks.all.append($0) }
        return (view.reactionRows, picks)
    }

    /// On while it already runs On writes nothing (it keeps following cmux.json); Off is a choice.
    @Test func pickingTheWakeValueThatRunsWritesNothing() async throws {
        let (_, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        let (rows, picks) = await Self.rows(ReactingChief(writes: continuation, own: nil))
        rows.pickedWake(rows.canWake)
        #expect(picks.all.isEmpty, "On while On runs writes nothing")
        let off = try #require(rows.canWake.itemArray.firstIndex { $0.representedObject as? String == "false" })
        rows.canWake.selectItem(at: off)
        rows.pickedWake(rows.canWake)
        #expect(picks.all == [["reactions_can_wake": "false"]], "the first write is Off: On wrote nothing")
    }

    @Test func eachChangeSendsItsField() async throws {
        let (_, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        let (rows, picks) = await Self.rows(ReactingChief(writes: continuation, own: nil))
        let off = try #require(rows.canWake.itemArray.firstIndex { $0.representedObject as? String == "false" })
        rows.canWake.selectItem(at: off)
        rows.pickedWake(rows.canWake)
        #expect(picks.all == [["reactions_can_wake": "false"]])
        rows.model.stringValue = "claude-sonnet-5-5"
        rows.editedModel(rows.model)
        #expect(picks.all.dropFirst(1) == [["classifier_model": "claude-sonnet-5-5"]])
        rows.prompt.stringValue = "  "
        rows.editedPrompt(rows.prompt)
        let cleared: [String: String?] = ["classifier_prompt": nil]
        #expect(picks.all.dropFirst(2) == [cleared], "an empty field clears this Chief's own value")
        #expect(picks.all.count == 3, "one write per change")
    }

    /// The classifier's harness, model and instructions sit behind a closed Classifier disclosure, and
    /// join the rows only when it opens; the Can Wake row shows at once.
    @Test func theClassifierFieldsStartClosedAndOpenOnTheDisclosure() async {
        let (_, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        let (rows, _) = await Self.rows(ReactingChief(writes: continuation, own: nil))
        let view: NSView = rows
        #expect(!rows.showsClassifier)
        #expect(rows.canWake.isDescendant(of: view), "Can Wake shows at once")
        for field in [rows.harness, rows.model, rows.prompt] { #expect(!field.isDescendant(of: view), "closed: not in the card") }
        rows.classifierToggle.performClick(nil)
        #expect(rows.showsClassifier)
        for field in [rows.harness, rows.model, rows.prompt] { #expect(field.isDescendant(of: view), "open: in the card") }
        #expect(rows.model.placeholderString?.contains("claude-haiku-5-5") == true, "filled before it opened")
        rows.classifierToggle.performClick(nil)
        #expect(!rows.showsClassifier)
        for field in [rows.harness, rows.model, rows.prompt] { #expect(!field.isDescendant(of: view), "closed again") }
    }

    @Test func theSetForwardsTheClassifierFields() {
        #expect(Set(["classifier_harness", "classifier_model", "classifier_prompt", "reactions_can_wake"]).isSubset(of: HomeChiefEngineSet.fieldKeys))
    }
}

/// The `chief.engine.set` fields the rows sent, in order.
@MainActor private final class ReactionPicks {
    var all: [[String: String?]] = []
}

/// A brain that resolved the classifier defaults; `own` is this Chief's own model (and then wake off).
private struct ReactingChief: HomeChiefEngineSource {
    let writes: AsyncStream<[String: String?]>.Continuation
    let own: String?
    var harness: String? = "claude"
    var isLocal: Bool { true }
    var place: String? { nil }

    var snapshot: HomeChiefSnapshot {
        var snapshot = HomeChiefSnapshot(harness: "claude", model: nil, effort: nil, avatar: nil, turns: [])
        snapshot.effective = HomeChiefReactionRowsTests.resolved
        snapshot.effective?.classifierHarness = harness
        if let own {
            snapshot.classifierModel = own
            snapshot.reactionsCanWake = "false"
            snapshot.effective?.reactionsCanWake = false
        }
        return snapshot
    }

    func read() async throws(HomeChiefEngineError) -> HomeChiefSnapshot { snapshot }

    func set(_ fields: [String: String?]) async throws(HomeChiefEngineError) -> HomeChiefSnapshot {
        writes.yield(fields)
        return snapshot
    }
}
