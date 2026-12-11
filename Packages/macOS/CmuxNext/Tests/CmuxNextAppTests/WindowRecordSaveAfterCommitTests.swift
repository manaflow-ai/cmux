import AppKit
@testable import CmuxNextApp
import Foundation
import Testing

/// A Cmd-N asks for a save of the window records (`WindowRecordSaver.stateDidChange`) in the press's turn. The save
/// started as a main-actor task, so it ran in that same main-thread turn, before the commit that shows the new
/// workspace's sidebar row. Its record build (`currentRecords`) and the record mirror's diff (`WindowRecordPatch`)
/// showed in the main-thread samples of the first Cmd-N after launch at about 1,500 workspaces. A save asked for in a
/// turn now starts after that turn's commit (or a short deadline when the window commits nothing). Counted, not timed:
/// the drains a save started (`WindowRecordSaves.started`).
@MainActor @Suite(.serialized)
struct WindowRecordSaveAfterCommitTests {
    @Test func aSaveAskedForInATurnStartsOnlyAfterThatTurn() async throws {
        let bench = try await SpaceSwitchBench(total: 60, registered: true)
        defer { bench.close() }
        let saver = bench.services.windows.recordSaver
        await saver.saves.drain?.value
        let before = saver.saves.started

        saver.requestSave()
        // The main-actor jobs this turn queued run now, as the press's turn runs its own before the commit.
        for _ in 0..<3 { await Task.yield() }
        #expect(saver.saves.started == before, "the save started in the turn that asked for it, before its commit")

        // It still runs: after the commit, or the deadline.
        for _ in 0..<400 where saver.saves.started == before { try await Task.sleep(for: .milliseconds(5)) }
        #expect(saver.saves.started == before + 1, "the save asked for never started")
    }

    /// The quit flush cannot wait for a commit: it starts the save at once and awaits it.
    @Test func theQuitFlushSavesAtOnce() async throws {
        let bench = try await SpaceSwitchBench(total: 60, registered: true)
        defer { bench.close() }
        let saver = bench.services.windows.recordSaver
        await saver.saves.drain?.value
        let before = saver.saves.started
        saver.requestSave()
        await saver.flushSaves()
        #expect(saver.saves.started > before, "the flush returned before any save started")
    }
}
