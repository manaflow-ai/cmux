#if canImport(Darwin)
import CmuxNextCompat
import Darwin
import Dispatch
import Foundation
import Testing

/// The app's own lines on standard error are written off the caller's thread (``OutputLines``). The stressed
/// sidebar-scroll benchmark measured one of them, `NotificationCenterService.note`'s, holding the main thread for
/// 205 ms in `write(2)`; behind a pipe nobody reads such a write never returns. Each test here gives the writer a pipe
/// the test alone reads (`UnreadPipe`).
@MainActor @Suite struct OutputLinesTests {
    /// How long the main actor may spend handing over 1,000 lines: 0.25 ms a line, where one write that waited for
    /// the reader takes the 2 s until `readAnyway` lets it go.
    static let handOverLimit = Duration.milliseconds(250)

    /// The lines and bytes a drop notice names (`cmux: output dropped lines=<n> bytes=<b>`); nil for any other line.
    nonisolated private static func dropNotice(_ line: String) -> (lines: Int, bytes: Int)? {
        let words = line.split(separator: " ")
        guard words.count == 5, line.hasPrefix("cmux: output dropped "),
              words[3].hasPrefix("lines="), words[4].hasPrefix("bytes="),
              let lines = Int(words[3].dropFirst(6)), let bytes = Int(words[4].dropFirst(6)) else { return nil }
        return (lines, bytes)
    }

    @Test func aCallerNeverWaitsForAReaderThatStoppedAndTheLinesComeInOrderWhenItIsBack() async throws {
        let pipe = try UnreadPipe()
        pipe.fill()
        let output = OutputLines(descriptor: pipe.writer)
        let rescue = pipe.readAnyway(after: 2)
        let clock = ContinuousClock()
        var slowest = Duration.zero
        let spent = clock.measure {
            for index in 0..<1_000 {
                let start = clock.now
                output.write("line \(index)")
                slowest = max(slowest, clock.now - start)
            }
        }
        rescue.cancel()
        #expect(spent < Self.handOverLimit, "1,000 lines took the caller \(spent): a write waited for the reader")
        print("output lines: 1,000 lines behind a full pipe nobody reads, caller \(spent), slowest call \(slowest)")
        // Nobody read: every line still waits, and none was dropped.
        #expect(output.counts == OutputLines.Counts(written: 0, dropped: 0, failed: 0, waiting: 1_000, waitingBytes: 8_890))
        // The reader is back.
        #expect(pipe.lines(1_000) == (0..<1_000).map { "line \($0)" })
        await output.settled()
        #expect(output.counts == OutputLines.Counts(written: 1_000, dropped: 0, failed: 0, waiting: 0, waitingBytes: 0))
        // Each written line's wait is counted: what a crash would have lost is what was still waiting.
        #expect(output.waits.lines.reduce(0, +) == 1_000)
        #expect(output.waits.longest > 0)
        #expect(output.report["written"] == 1_000 && output.report["waiting"] == 0)
        #expect(output.report["wait_max_ms"] == Double(output.waits.longest) / 1_000)
        print("output lines: waits of 1,000 lines behind a reader that came back, p50 \(output.report["wait_p50_ms"] ?? -1) ms, p99 \(output.report["wait_p99_ms"] ?? -1) ms, max \(output.report["wait_max_ms"] ?? -1) ms")
        await pipe.close { await output.settled() }
    }

    @Test func waitsAreCountedByBoundAndReadAsPercentiles() {
        var waits = OutputLines.Waits()
        #expect(waits.atMost(0.99) == 0)
        for _ in 0..<98 { waits.add(40) }
        waits.add(900)
        waits.add(3_000_000)
        #expect(waits.longest == 3_000_000)
        #expect(waits.lines.first == 98 && waits.lines.last == 1)
        // 98 of 100 waited at most 100 us (their longest: 40), the 99th at most 1 ms (900), the last longer than every bound.
        #expect(waits.atMost(0.5) == 100)
        #expect(waits.atMost(0.99) == 1_000)
        #expect(waits.atMost(1) == 3_000_000)
        var one = OutputLines.Waits()
        one.add(40)
        #expect(one.atMost(0.99) == 40)
    }

    /// A reader that reads: what a line waits, and what the quit's wait for an empty queue costs.
    @Test func withAReaderThatReadsALineWaitsMicrosecondsAndAnEmptyQueueSettlesAtOnce() async throws {
        let pipe = try UnreadPipe()
        let output = OutputLines(descriptor: pipe.writer)
        let clock = ContinuousClock()
        var read = 0
        for round in 0..<20 {
            for index in 0..<50 { output.write("round \(round) line \(index)") }
            read += pipe.lines(50).count
        }
        await output.settled()
        #expect(read == 1_000)
        #expect(output.counts.written == 1_000)
        let report = output.report
        print("output lines: 1,000 lines to a reader that reads, wait p50 \(report["wait_p50_ms"] ?? -1) ms, p99 \(report["wait_p99_ms"] ?? -1) ms, max \(report["wait_max_ms"] ?? -1) ms")
        #expect((report["wait_p99_ms"] ?? .infinity) < 1_000)
        // Nothing is queued: settling an empty queue returns without hopping to the utility writer queue.
        var slowest = Duration.zero
        for _ in 0..<100 {
            let start = clock.now
            await output.settled()
            slowest = max(slowest, clock.now - start)
        }
        print("output lines: settled() with an empty queue, slowest of 100: \(slowest)")
        #expect(slowest < .milliseconds(250), "an empty queue took \(slowest) to settle: a quit would wait that long")
        await pipe.close { await output.settled() }
    }

    @Test func aLineOverTheBoundIsDroppedCountedAndSaidInTheStream() async throws {
        let pipe = try UnreadPipe()
        pipe.fill()
        // Room for eight 8-byte lines.
        let output = OutputLines(descriptor: pipe.writer, capacity: 64)
        let rescue = pipe.readAnyway(after: 2)
        for index in 0..<12 { output.write("line \(index + 10)") }
        rescue.cancel()
        #expect(output.counts == OutputLines.Counts(written: 0, dropped: 4, failed: 0, waiting: 8, waitingBytes: 64))
        // The reader is back: the eight that waited, then how many did not fit, then what came after.
        var lines = pipe.lines(9)
        // Every drop is said once this returns: the writer's queue ends its round only with no line and no drop left.
        await output.settled()
        output.write("line 22")
        await output.settled()
        lines += pipe.lines(1)
        // The drops are said after the batch of lines the writer held when they came. Its queue may take that batch
        // while the caller is still handing over lines that do not fit, so the four drops come in one notice or in
        // several; together they name each dropped line once, they stand where the gap is, and nothing else does.
        let kept = (10..<18).map { "line \($0)" }
        let between = Array(lines.dropFirst(8).dropLast())
        let said = between.compactMap { Self.dropNotice($0) }
        var (saidLines, saidBytes) = (0, 0)
        for notice in said {
            saidLines += notice.lines
            saidBytes += notice.bytes
        }
        #expect(Array(lines.prefix(8)) == kept)
        #expect(lines.last == "line 22")
        #expect(said.count == between.count, "a line that is no drop notice stands in the gap: \(between)")
        #expect(saidLines == 4, "the notices in the gap: \(between)")
        #expect(saidBytes == 32, "the notices in the gap: \(between)")
        #expect(output.counts == OutputLines.Counts(written: 9, dropped: 4, failed: 0, waiting: 0, waitingBytes: 0))
        await pipe.close { await output.settled() }
    }

    @Test func linesFromSeveralThreadsStayWholeAndKeepEachThreadsOrder() async throws {
        let pipe = try UnreadPipe()
        let output = OutputLines(descriptor: pipe.writer)
        let threads = 4, each = 500
        // The writers are child tasks, off the main actor and beside each other; the test awaits them and blocks no
        // thread. A write only queues its line, so they end whether or not the pipe is read. No closure of this
        // main-actor test goes to a Dispatch queue: one that did (a group's `notify`) was compiled as the main
        // actor's, and the runtime's isolation check ended the test process when the queue ran it.
        await withTaskGroup(of: Void.self) { writers in
            for thread in 0..<threads {
                writers.addTask { for index in 0..<each { output.write("thread \(thread) line \(index)") } }
            }
        }
        let lines = pipe.lines(threads * each)
        #expect(lines.count == threads * each)
        for thread in 0..<threads {
            #expect(lines.filter { $0.hasPrefix("thread \(thread) ") } == (0..<each).map { "thread \(thread) line \($0)" })
        }
        await pipe.close { await output.settled() }
    }

    @Test func aWriteTheDescriptorRefusesIsCountedAndEndsNothing() async throws {
        let pipe = try UnreadPipe()
        let output = OutputLines(descriptor: pipe.writer)
        // The reader is gone before the first line: each write fails with EPIPE.
        await pipe.close {
            for index in 0..<10 { output.write("line \(index)") }
            await output.settled()
        }
        #expect(output.counts == OutputLines.Counts(written: 0, dropped: 0, failed: 10, waiting: 0, waitingBytes: 0))
    }

    @Test func settledReturnsOnlyWhenTheLinesBeforeItAreWritten() async throws {
        let pipe = try UnreadPipe()
        pipe.fill()
        let output = OutputLines(descriptor: pipe.writer)
        for index in 0..<10 { output.write("line \(index)") }
        let waited = Mutex(false)
        let settling = Task { await output.settled(); waited.withLock { $0 = true } }
        // The reader has stopped: the wait goes on (a quit bounds it with its step's limit) and holds no thread of the caller's.
        try await Task.sleep(for: .milliseconds(100))
        let returned = waited.withLock { $0 }
        #expect(!returned)
        #expect(output.counts.waiting == 10)
        #expect(pipe.lines(10) == (0..<10).map { "line \($0)" })
        await settling.value
        #expect(output.counts == OutputLines.Counts(written: 10, dropped: 0, failed: 0, waiting: 0, waitingBytes: 0))
        await pipe.close { await output.settled() }
    }
}
#endif
