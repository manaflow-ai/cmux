import AppKit
import CmuxNextHomeModel
@testable import CmuxNextHomeEngine
import Testing

/// The Chief Settings popover's harness pick works as Meet Chief's harness step does (Lucas 2026-12-08: "just
/// optimistically let the user choose"). It ran one real hello turn first and set nothing when that failed, so a
/// switch often did not take. Now the pick is written at once, on the new harness's own model and effort.
@MainActor @Suite struct HomeChiefHarnessPickTests {
    static func view(_ writes: AsyncStream<[String: String?]>.Continuation) async -> HomeChiefSettingsView {
        let view = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory, source: PickedChief(writes: writes))
        await view.refresh().value
        return view
    }

    @Test func aNewHarnessIsWrittenAtOnceOnItsOwnModelAndEffort() async {
        let (writes, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        let view = await Self.view(continuation)
        await view.pickHarness(ChiefBackend.codex.id).value
        continuation.finish()
        var sent: [[String: String?]] = []
        for await write in writes { sent.append(write) }
        let expected: [String: String?] = ["harness": ChiefBackend.codex.id, "model": nil, "effort": nil, "speed": nil]
        #expect(sent == [expected])
        #expect(view.harness.selectedItem?.representedObject as? String == ChiefBackend.codex.id)
        #expect(view.harness.isEnabled)
        #expect(view.failure.isHidden)
    }

    /// The harness the turns run on again keeps its model and effort: only the harness is written.
    @Test func theSameHarnessKeepsItsModelAndEffort() async {
        let (writes, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        let view = await Self.view(continuation)
        await view.pickHarness(ChiefBackend.claude.id).value
        continuation.finish()
        var sent: [[String: String?]] = []
        for await write in writes { sent.append(write) }
        let expected: [String: String?] = ["harness": ChiefBackend.claude.id]
        #expect(sent == [expected])
    }

    /// A harness the brain refuses shows what it still runs, and the note says why.
    @Test func aRefusedHarnessShowsWhatTheBrainStillRuns() async {
        let (writes, continuation) = AsyncStream.makeStream(of: [String: String?].self)
        let view = HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory,
                                         source: PickedChief(writes: continuation, refuses: true))
        await view.refresh().value
        // The popup shows the pick at once, as a click on it does.
        let codex = view.harness.itemArray.firstIndex { $0.representedObject as? String == ChiefBackend.codex.id }
        view.harness.selectItem(at: codex ?? 0)
        #expect(view.harness.selectedItem?.representedObject as? String == ChiefBackend.codex.id)
        await view.pickHarness(ChiefBackend.codex.id).value
        continuation.finish()
        #expect(view.harness.selectedItem?.representedObject as? String == ChiefBackend.claude.id)
        #expect(!view.failure.isHidden)
        #expect(view.harness.isEnabled)
    }
}

/// A brain on Claude that records each write, and refuses them when `refuses`.
private struct PickedChief: HomeChiefEngineSource {
    let writes: AsyncStream<[String: String?]>.Continuation
    var refuses = false
    var isLocal: Bool { true }
    var place: String? { nil }

    func read() async throws(HomeChiefEngineError) -> HomeChiefSnapshot {
        HomeChiefSnapshot(harness: ChiefBackend.claude.id, model: nil, effort: nil, avatar: nil, turns: [])
    }

    func set(_ fields: [String: String?]) async throws(HomeChiefEngineError) -> HomeChiefSnapshot {
        writes.yield(fields)
        if refuses { throw .refused(reason: "harness", message: "codex is not available") }
        var snapshot = try await read()
        if let harness = fields["harness"] { snapshot.harness = harness }
        return snapshot
    }
}
