import CmuxNextCompat
@testable import CmuxNextTerminal
import Foundation
import Testing

/// A terminal's output waits while its pane moves in a split, a close or a zoom (``TerminalOutputPause``), and only
/// then: the wait is bounded by the pause itself, keeps the events' order, ends for good at a close, and cannot be
/// chained by moves that follow each other into a long freeze of a terminal that streams.
@Suite(.timeLimit(.minutes(1))) struct TerminalOutputPauseTests {
    /// The order in which events passed the pause.
    private nonisolated final class Order: Sendable {
        private let passed = Mutex<[Int]>([])
        var values: [Int] { passed.withLock { $0 } }
        func add(_ value: Int) { passed.withLock { $0.append(value) } }
    }

    /// An event loop as the session's: each event waits for the pause, then is handled, in order.
    private static func loop(_ events: AsyncStream<Int>, pause: TerminalOutputPause, into order: Order) -> Task<Void, Never> {
        Task.detached {
            for await event in events {
                if pause.isPaused { await pause.passed() }
                order.add(event)
            }
        }
    }

    private static func eventually(seconds: Double = 5, _ done: @Sendable () -> Bool) async -> Bool {
        let end = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < end {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return done()
    }

    @Test func atRestNothingWaits() async {
        let pause = TerminalOutputPause()
        #expect(!pause.isPaused)
        await pause.passed()
        #expect(pause.stats == TerminalOutputPause.Stats())
    }

    /// Events that come in a pause are handled after its end, all of them, in the order they came.
    @Test func eventsOfAPauseWaitForItsEndAndKeepTheirOrder() async {
        let pause = TerminalOutputPause(limit: .seconds(30))
        let (events, sink) = AsyncStream<Int>.makeStream()
        let order = Order()
        let task = Self.loop(events, pause: pause, into: order)
        sink.yield(0)
        #expect(await Self.eventually { order.values == [0] })
        #expect(pause.begin())
        for event in 1...200 { sink.yield(event) }
        try? await Task.sleep(for: .milliseconds(60))
        #expect(order.values == [0], "an event passed a pause that was on: \(order.values.prefix(5))")
        pause.end()
        #expect(await Self.eventually { order.values.count == 201 })
        #expect(order.values == Array(0...200), "the pause dropped or reordered events")
        #expect(pause.stats.pauses == 1)
        #expect(pause.stats.expired == 0)
        sink.finish()
        await task.value
    }

    /// A move that never ends cannot hold the output: the pause ends at its limit by its own timer.
    @Test func aPauseWhoseMoveNeverEndsEndsAtItsLimit() async {
        let pause = TerminalOutputPause(limit: .milliseconds(80))
        let (events, sink) = AsyncStream<Int>.makeStream()
        let order = Order()
        let task = Self.loop(events, pause: pause, into: order)
        let began = ContinuousClock.now
        #expect(pause.begin())
        sink.yield(1)
        #expect(await Self.eventually { order.values == [1] }, "the event never passed: the pause has no bound")
        let waited = began.duration(to: .now)
        #expect(waited >= .milliseconds(60), "the pause ended before its limit: \(waited)")
        #expect(waited < .seconds(2), "the pause outlasted its limit: \(waited)")
        #expect(!pause.isPaused)
        #expect(pause.stats.expired == 1)
        // The move's own end, late: nothing to end, and no count.
        pause.end()
        #expect(pause.stats.pauses == 1)
        sink.finish()
        await task.value
    }

    /// A begin while paused (a second move over the first) keeps the first one's deadline.
    @Test func aBeginInAPauseDoesNotPushItsDeadlineOut() async {
        let pause = TerminalOutputPause(limit: .milliseconds(120))
        let began = ContinuousClock.now
        #expect(pause.begin())
        for _ in 0..<6 {
            try? await Task.sleep(for: .milliseconds(30))
            // Paused: true; once the first deadline passed, a new begin is refused (the output's share).
            _ = pause.begin()
        }
        #expect(await Self.eventually { !pause.isPaused })
        #expect(began.duration(to: .now) < .seconds(2))
        #expect(pause.stats.pauses == 1, "a begin inside a pause, or right after it, began a pause of its own")
        #expect(pause.stats.expired == 1)
    }

    /// After a pause the terminal takes output for as long as the pause lasted before it pauses again: moves that
    /// follow each other keep a terminal that streams quiet for at most half of the time.
    @Test func aPauseRightAfterAPauseIsRefused() {
        let pause = TerminalOutputPause(limit: .seconds(30))
        defer { pause.close() }
        let start = ContinuousClock.now
        #expect(pause.begin(now: start))
        pause.end(now: start.advanced(by: .milliseconds(100)))
        #expect(!pause.begin(now: start.advanced(by: .milliseconds(150))), "a pause began 50 ms after a 100 ms pause")
        #expect(!pause.isPaused)
        #expect(!pause.begin(now: start.advanced(by: .milliseconds(199))))
        #expect(pause.begin(now: start.advanced(by: .milliseconds(200))), "no pause began after the output had its share")
        #expect(pause.stats.pauses == 2)
        #expect(pause.stats.refused == 2)
        #expect(pause.stats.longest == .milliseconds(100))
    }

    /// Seven moves 200 ms apart, each 150 ms long (the film's seven splits): the terminal is quiet for at most half
    /// of the stretch, never longer than one move at once.
    @Test func sevenMovesInARowPauseAtMostHalfOfTheTime() {
        let pause = TerminalOutputPause(limit: .milliseconds(300))
        defer { pause.close() }
        let start = ContinuousClock.now
        var quiet = Duration.zero
        for move in 0..<7 {
            let begin = start.advanced(by: .milliseconds(200 * move))
            let paused = pause.begin(now: begin)
            pause.end(now: begin.advanced(by: .milliseconds(150)))
            if paused { quiet += .milliseconds(150) }
        }
        #expect(quiet <= .milliseconds(700), "quiet for \(quiet) of 1.4 s")
        #expect(pause.stats.longest <= .milliseconds(150))
        #expect(pause.stats.pauses + pause.stats.refused == 7)
    }

    /// A key typed into the terminal ends its pause at once: the key's echo does not wait for the pane's move.
    @Test func aKeyEndsAPauseAtOnce() async {
        let pause = TerminalOutputPause(limit: .seconds(30))
        let (events, sink) = AsyncStream<Int>.makeStream()
        let order = Order()
        let task = Self.loop(events, pause: pause, into: order)
        #expect(pause.begin())
        sink.yield(1)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(order.values.isEmpty)
        let typed = ContinuousClock.now
        pause.endForInput()
        #expect(await Self.eventually { order.values == [1] })
        #expect(typed.duration(to: .now) < .milliseconds(500), "the echo waited \(typed.duration(to: .now)) after the key")
        #expect(pause.stats.typed == 1 && pause.stats.expired == 0)
        // The move's own end, after it: nothing to end.
        pause.end()
        #expect(pause.stats.pauses == 1)
        sink.finish()
        await task.value
    }

    /// The session closed: a pause ends, its events go on (to the loop's cancel), and nothing pauses again.
    @Test func aCloseEndsAPauseForGood() async {
        let pause = TerminalOutputPause(limit: .seconds(30))
        let (events, sink) = AsyncStream<Int>.makeStream()
        let order = Order()
        let task = Self.loop(events, pause: pause, into: order)
        #expect(pause.begin())
        sink.yield(1)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(order.values.isEmpty)
        pause.close()
        #expect(await Self.eventually { order.values == [1] }, "a closed session's loop stayed parked")
        #expect(!pause.begin(), "a closed session's pause began again")
        #expect(!pause.isPaused)
        sink.finish()
        await task.value
    }
}
