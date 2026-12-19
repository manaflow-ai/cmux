@testable import CmuxNextApp
import CmuxNextCompat
import CmuxNextCrashReporting
import Foundation
import Testing

/// The run marker (`run.json`) carries the crash context's footprint, a `task_info` of the whole task that waits for
/// the kernel's VM map. A diagnostic never makes a system call on the main thread (v229, 2026-10-30: a diagnostic's
/// process read stalled the main thread 1,261 ms), so the marker's bytes, and the footprint in them, are made on
/// the marker's writer queue.
@Suite(.timeLimit(.minutes(1))) struct RunMarkerFileTests {
    /// Records where each encode ran. Nonisolated: the encode calls it on the marker's writer queue, as the product
    /// runs it (this target is main-actor by default); the Mutex makes it safe from any thread.
    nonisolated final class Encodes: Sendable {
        // concurrency-allow: test recorder; the encode appends from the writer queue, the test reads after the write.
        private let state = Mutex<[Bool]>([])

        func note(onMain: Bool) { state.withLock { $0.append(onMain) } }
        var onMain: [Bool] { state.withLock { $0 } }
    }

    @MainActor @Test func theMarkerBytesAreMadeOffTheMainThread() async {
        let encodes = Encodes()
        let directory = URL(fileURLWithPath: "/nonexistent-run-marker-test", isDirectory: true)
        let file = RunMarkerFile(url: directory.appending(path: "run.json"), signalURL: directory.appending(path: "run.signal"),
                                 writer: { _, _ in })
        // As AppRunMarker.record(context:) submits on the main actor.
        let ticket = file.submit(encoding: {
            encodes.note(onMain: pthread_main_np() != 0)
            return Data("{}".utf8)
        })
        #expect(ticket != 0)
        #expect(await file.written(ticket, timeout: .seconds(30)))
        #expect(encodes.onMain == [false], "the marker's bytes were made on the main thread")
    }

    /// Quit's close waits for at most one disk write, never for bytes being made (their footprint read can wait for
    /// the kernel), and nothing is written after it. The encode here holds until the close has returned: a close
    /// that waited for it never returns, and the suite's time limit fails the test.
    @Test func closeDoesNotWaitForBytesBeingMade() async {
        let gate = DispatchSemaphore(value: 0)
        let writes = Encodes()
        let directory = URL(fileURLWithPath: "/nonexistent-run-marker-test", isDirectory: true)
        let file = RunMarkerFile(url: directory.appending(path: "run.json"), signalURL: directory.appending(path: "run.signal"),
                                 writer: { _, _ in writes.note(onMain: false) })
        let (started, began) = AsyncStream<Void>.makeStream()
        let ticket = file.submit(encoding: {
            began.yield()
            gate.wait()
            return Data("{}".utf8)
        })
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        await Task.detached { file.close() }.value
        gate.signal()
        await file.drained()
        #expect(await file.written(ticket, timeout: .seconds(30)), "a closed file answers true")
        #expect(writes.onMain.isEmpty, "nothing is written after close")
        #expect(file.writeCount == 0)
    }

    /// cmux#85350: a marker write stuck in the kernel (another process's APFS clone held the volume 40 s) held the main
    /// thread in applicationWillTerminate, because close waited for the lock that write held. Close returns while the
    /// write is still stuck, and once it ends the marker files are gone: nothing it wrote outlives the close.
    @Test func closeReturnsWhileAWriteIsStuckAndRemovesTheMarkerAfterIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "run-marker-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let run = directory.appending(path: "run.json"), signal = directory.appending(path: "run.signal")
        try Data().write(to: signal)
        let disk = DispatchSemaphore(value: 0)
        let (entered, enter) = AsyncStream<Void>.makeStream()
        let file = RunMarkerFile(url: run, signalURL: signal, writer: { data, url in
            enter.yield()
            // concurrency-allow: test writer on the marker's queue; stands in for a write stuck in the kernel.
            disk.wait()
            try RunMarkerFile.replaceAtomically(data, to: url)
        })
        file.submit(Data("{\"pid\":1}".utf8))
        var iterator = entered.makeAsyncIterator()
        _ = await iterator.next()
        let closedInTime = await returnsOnItsOwnThread(within: .seconds(5)) { file.close() }
        disk.signal()
        await file.drained()
        #expect(closedInTime, "close waited for a write stuck on the disk")
        for url in [run, signal] {
            #expect(!FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) outlived the close")
        }
    }

    /// The bytes carry the footprint read when they are made, not the snapshot's.
    @Test func theEncodingReadsTheFootprintWhenItRuns() throws {
        var run = PreviousRun(pid: 4242, launched: Date(timeIntervalSince1970: 1_000), recovery: false, survived: false, signal: nil)
        run.context = CrashContext(updated: Date(timeIntervalSince1970: 1_000), windows: 1, workspaces: 1, tabKinds: ["pty"],
                                   focusedPane: "pty", browserEngine: nil, browserFailures: 0, footprintMegabytes: 0, actions: [])
        let data = try #require(AppRunMarker.encoding(run, footprint: { (977, 1_200) })())
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        #expect(try decoder.decode(PreviousRun.self, from: data).context?.footprintMegabytes == 977)
        #expect(try decoder.decode(PreviousRun.self, from: data).context?.footprintPeakMegabytes == 1_200)
    }

    @Test func aSignalLessHighFootprintRunIsClassifiedAsLikelyOOM() {
        var run = PreviousRun(pid: 4242, launched: Date(), recovery: false, survived: true, signal: nil)
        run.context = CrashContext(updated: Date(), windows: 1, workspaces: 1, tabKinds: ["browser"],
                                   focusedPane: "browser", browserEngine: "ready", browserFailures: 0,
                                   footprintMegabytes: MemoryPressureReporter.defaultHighFootprintMegabytes, actions: [])
        #expect(LaunchRecovery.decide(previous: run).likelyOOM)
        #expect(LaunchRecovery.decide(previous: run).previous != nil)
        run.quitting = true
        #expect(!LaunchRecovery.decide(previous: run).likelyOOM)
    }
}

/// Runs `work` on a thread of its own (as the quit deadline runs its end), and answers whether it returned within
/// `limit`. Nothing blocks a Swift concurrency thread: a `work` that never returns fails the test in `limit`, and its
/// thread is let go by the test's own cleanup.
nonisolated func returnsOnItsOwnThread(within limit: Duration, _ work: @escaping @Sendable () -> Void) async -> Bool {
    let (done, finish) = AsyncStream<Void>.makeStream()
    Thread {
        work()
        finish.yield()
        finish.finish()
    }.start()
    return await withTaskGroup(of: Bool.self) { group in
        group.addTask {
            for await _ in done { return true }
            return false
        }
        group.addTask {
            try? await Task.sleep(for: limit)
            return false
        }
        let first = await group.next() ?? false
        group.cancelAll()
        return first
    }
}
