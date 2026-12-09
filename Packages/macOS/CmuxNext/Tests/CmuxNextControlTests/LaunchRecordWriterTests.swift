import CmuxNextCompat
import CmuxNextControl
import CmuxNextWakeups
import CmuxNextWakeupsTestSupport
import Dispatch
import Foundation
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1))) struct LaunchRecordWriterTests {
    @Test func debounceWritesLatestStateOffMain() async throws {
        let clock = ManualClock()
        let work = BackgroundWork(cpuWidth: 1, label: "test.launch-record")
        let (written, report) = AsyncStream<(String, Bool)>.makeStream()
        let calls = Mutex(0)
        var socket = "old"
        let writer = LaunchRecordWriter(url: URL(filePath: "/unused/launch-record.bin"), work: work, clock: clock,
            write: { value, _ in
                calls.withLock { $0 += 1 }
                report.yield((value.sessionSocketPath, Thread.isMainThread))
                return true
            }, snapshot: { LaunchRecordSnapshot(sessionSocketPath: socket) })
        writer.schedule()
        socket = "new"
        writer.schedule()
        writer.schedule()
        try await clock.waitForSleeper()
        clock.advance(by: .milliseconds(499))
        #expect(calls.withLock { $0 } == 0)
        clock.advance(by: .milliseconds(1))
        var iterator = written.makeAsyncIterator()
        let result = try #require(await iterator.next())
        await work.shutdown()
        #expect(result.0 == "new")
        #expect(!result.1)
        #expect(calls.withLock { $0 } == 1)
    }

    @Test func quitWaitsForOldWriteThenStoresFinalSnapshot() async throws {
        let work = BackgroundWork(cpuWidth: 1, label: "test.launch-record.quit")
        let release = DispatchSemaphore(value: 0)
        let calls = Mutex<[String]>([])
        let (started, report) = AsyncStream<Void>.makeStream()
        var socket = "old"
        let writer = LaunchRecordWriter(url: URL(filePath: "/unused/launch-record.bin"), work: work,
            write: { value, _ in
                if value.sessionSocketPath == "old" {
                    report.yield(())
                    release.wait()
                }
                calls.withLock { $0.append(value.sessionSocketPath) }
                return true
            }, snapshot: { LaunchRecordSnapshot(sessionSocketPath: socket) })
        let first = Task { await writer.flush() }
        var iterator = started.makeAsyncIterator()
        _ = try #require(await iterator.next())
        socket = "final"
        writer.schedule() // quit cancels this debounce and captures final state immediately
        let unblock = Task { @MainActor in release.signal() }
        await writer.flush()
        await unblock.value
        await first.value
        #expect(calls.withLock { $0 } == ["old", "final"])
        await work.shutdown()
    }

    /// A save that does not reach the file is counted (`saves.refused`), beside the ones that did. For a whole launch
    /// of a session with about 1,500 workspaces every save was refused (the record was over its bound) and all that
    /// said so was one log line per save: the next launch started from the record of an earlier one. The count is
    /// what a check reads (`debug.windows`, `launch_record`).
    @Test func aSaveThatIsRefusedIsCounted() async {
        let work = BackgroundWork(cpuWidth: 1, label: "test.launch-record.counted")
        var accepts = true
        let answers = Mutex<[Bool]>([])
        let writer = LaunchRecordWriter(url: URL(filePath: "/unused/launch-record.bin"), work: work,
            write: { value, _ in
                let accepted = value.sessionSocketPath == "accepted"
                answers.withLock { $0.append(accepted) }
                return accepted
            }, snapshot: { LaunchRecordSnapshot(sessionSocketPath: accepts ? "accepted" : "refused") })
        #expect(writer.saves == LaunchRecordSaves())
        await writer.flush()
        #expect(writer.saves == LaunchRecordSaves(written: 1, refused: 0))
        accepts = false
        await writer.flush()
        await writer.flush()
        #expect(writer.saves == LaunchRecordSaves(written: 1, refused: 2))
        accepts = true
        await writer.flush()
        #expect(writer.saves == LaunchRecordSaves(written: 2, refused: 2))
        #expect(writer.saves.report == ["written": 2, "refused": 2])
        #expect(answers.withLock { $0 } == [true, false, false, true])
        await work.shutdown()
    }

    /// The same count with the app's own encoder (cmux-launch-record through `LaunchRecordEncoding.write`): a record
    /// over the format's 64 KiB bound is refused, counted, and leaves the file of the save before it; the next record
    /// under the bound is written.
    @Test func theEncoderRefusesARecordOverItsBoundAndTheFileOfTheSaveBeforeStays() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "launch-record-writer-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "launch-record.bin", directoryHint: .notDirectory)
        let work = BackgroundWork(cpuWidth: 1, label: "test.launch-record.bound")
        var tabs = ["tab-1"]
        let writer = LaunchRecordWriter(url: url, work: work) {
            LaunchRecordSnapshot(windows: [LaunchRecordWindowSnapshot(id: "window-1", frame: CGRect(x: 10, y: 20, width: 900, height: 600),
                                                                      workspaceID: "workspace-1", tabIDs: tabs)],
                                 sessionSocketPath: "/tmp/cmux-test.sock")
        }
        await writer.flush()
        #expect(writer.saves == LaunchRecordSaves(written: 1, refused: 0))
        let first = try Data(contentsOf: url)
        #expect(first.count < 1024, "one window with one tab takes \(first.count) bytes")
        // 3,000 shown tabs of 35 bytes each are past the bound (3,000 x 37 bytes).
        tabs = (0..<3_000).map { "tab_" + String(repeating: "a", count: 26) + String(10_000 + $0) }
        await writer.flush()
        #expect(writer.saves == LaunchRecordSaves(written: 1, refused: 1))
        let kept = try Data(contentsOf: url)
        #expect(kept == first, "a refused save leaves the file of the save before it")
        tabs = ["tab-1", "tab-2"]
        await writer.flush()
        #expect(writer.saves == LaunchRecordSaves(written: 2, refused: 1))
        let last = try Data(contentsOf: url)
        #expect(last.count > first.count, "the record under the bound was written after the refused one")
        await work.shutdown()
    }
}
