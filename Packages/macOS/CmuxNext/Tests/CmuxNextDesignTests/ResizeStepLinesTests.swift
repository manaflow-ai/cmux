import CmuxNextCompat
@testable import CmuxNextDesign
import Dispatch
import Foundation
import Testing

/// The live-resize step log writes its lines off the main thread (``ResizeStepLines``): a resize bench on a loaded Mac
/// measured the main thread blocked about 20 ms per step-log call while a `log stream` client was attached, so the main
/// thread now only queues a line. These pin what a reader of the log relies on: every line, in order, with its own
/// queue time; a line queued after a drain ended is still written; and a full queue drops lines with a marker placed
/// where they went.
@Suite struct ResizeStepLinesTests {
    /// Collects the written lines.
    nonisolated final class Sink: Sendable {
        let lines = Mutex([String]())
        func write(_ text: String) { lines.withLock { $0.append(text) } }
        var written: [String] { lines.withLock { $0 } }
    }

    /// Waits until every block queued on `writer` so far has run (the drain is one of them).
    static func settle(_ writer: DispatchQueue) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in writer.async { done.resume() } }
    }

    /// The `at=` of a written line.
    static func at(_ text: String) -> UInt64? {
        guard let range = text.range(of: " at=", options: .backwards) else { return nil }
        return UInt64(text[range.upperBound...])
    }

    @Test func linesAreWrittenInOrderWithTheirOwnQueueTime() async {
        let sink = Sink()
        let writer = DispatchQueue(label: "test.live-resize-log")
        let log = ResizeStepLines(writer: writer, sink: { sink.write($0) })
        log.post(kind: "window", step: 7, phase: "set_frame", ms: 1.5, detail: " acted=1")
        log.post(kind: "window", step: 7, phase: "step_commit", ms: 12.25, detail: " lines=2 log_us=3.0")
        log.post(kind: "divider", step: 8, phase: "tick", ms: 0, detail: "")
        await Self.settle(writer)
        let written = sink.written
        #expect(written.count == 3)
        #expect(written[0].hasPrefix("window step=7 set_frame ms=1.500 acted=1 at="))
        #expect(written[1].hasPrefix("window step=7 step_commit ms=12.250 lines=2 log_us=3.0 at="))
        #expect(written[2].hasPrefix("divider step=8 tick ms=0.000 at="))
        let times = written.compactMap(Self.at)
        #expect(times.count == 3)
        #expect(times == times.sorted(), "each line carries the time it was queued, in queue order")
    }

    /// The lost wake-up a drain flag can cause: a line queued after the last drain emptied the queue schedules one of
    /// its own.
    @Test func aLineQueuedAfterADrainEndedIsWritten() async {
        let sink = Sink()
        let writer = DispatchQueue(label: "test.live-resize-log")
        let log = ResizeStepLines(writer: writer, sink: { sink.write($0) })
        log.post(kind: "window", step: 1, phase: "set_frame", ms: 1, detail: "")
        await Self.settle(writer)
        log.post(kind: "window", step: 2, phase: "set_frame", ms: 2, detail: "")
        await Self.settle(writer)
        #expect(sink.written.map { $0.components(separatedBy: " ")[1] } == ["step=1", "step=2"])
    }

    /// A full queue drops the newest lines, and the marker that counts them comes right after the lines they followed,
    /// naming the steps and times they spanned.
    @Test func aFullQueueDropsLinesAndSaysWhichAfterTheBatchTheyFollowed() async {
        let sink = Sink()
        let writer = DispatchQueue(label: "test.live-resize-log")
        let log = ResizeStepLines(capacity: 3, writer: writer, sink: { sink.write($0) })
        writer.suspend()  // the writer falls behind: nothing is taken while five lines come
        for step in UInt64(1)...5 { log.post(kind: "window", step: step, phase: "set_frame", ms: 1, detail: "") }
        writer.resume()
        await Self.settle(writer)
        log.post(kind: "window", step: 6, phase: "set_frame", ms: 1, detail: "")
        await Self.settle(writer)
        let written = sink.written
        #expect(written.count == 5)
        #expect(written[0...2].map { $0.components(separatedBy: " ")[1] } == ["step=1", "step=2", "step=3"])
        #expect(written[3].hasPrefix("log_dropped lines=2 first_step=4 last_step=5 first_at="))
        #expect(written[4].hasPrefix("window step=6 set_frame"), "the queue takes lines again once the writer caught up")
        if let dropped = Self.at(written[3]), let kept = Self.at(written[2]), let next = Self.at(written[4]) {
            #expect(kept <= dropped && dropped <= next, "the marker's time is the last dropped line's")
        } else {
            Issue.record("every written line ends in at=<ticks>")
        }
    }
}
