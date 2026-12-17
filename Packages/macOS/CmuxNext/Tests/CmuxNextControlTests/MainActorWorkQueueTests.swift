@testable import CmuxNextControl
import Foundation
import CmuxNextCompat
import Testing

@Suite(.timeLimit(.minutes(1))) struct MainActorWorkQueueTests {
    /// A full queue answers busy at once instead of waiting for room. No
    /// frame fires before the third call, so a queue that waited would answer
    /// a timeout at the deadline; the bound is far below it. A 100 ms bound
    /// measured 289 ms on a loaded runner (#17611).
    @Test func failsFastWithBusyBeyondTheLimit() async throws {
        let frames = ManualFrameSource()
        let queue = MainActorWorkQueue(limits: .init(maxPending: 2), frameSource: frames)
        let deadline = ContinuousClock.now + .seconds(30)
        async let first: Int = queue.run(connection: ControlConnectionID(rawValue: 1), method: "a", deadline: deadline) { 1 }
        async let second: Int = queue.run(connection: ControlConnectionID(rawValue: 2), method: "b", deadline: deadline) { 2 }
        let waitDeadline17 = ContinuousClock.now + .seconds(60)
        while queue.stats.pending < 2, ContinuousClock.now < waitDeadline17 { await Task.yield() }
        if queue.stats.pending < 2 { Issue.record("timed out after 60 s waiting for: queue.stats.pending < 2") }
        let started = ContinuousClock.now
        await #expect(throws: ControlError.busy(pending: 2, limit: 2)) {
            _ = try await queue.run(connection: ControlConnectionID(rawValue: 3), method: "c", deadline: deadline) { 3 }
        }
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(queue.stats.rejectedBusy == 1)
        await frames.fire()
        #expect(try await first + second == 3)
    }

    @Test func aRequestThatTimesOutWhileQueuedNeverRuns() async throws {
        let frames = ManualFrameSource()
        let queue = MainActorWorkQueue(frameSource: frames)
        let ran = Shared(false)
        let started = ContinuousClock.now
        await #expect(throws: ControlError.self) {
            try await queue.run(method: "workspace.create", deadline: .now + .milliseconds(100)) { ran.withLock { $0 = true } }
        }
        #expect(ContinuousClock.now - started < .seconds(1))
        #expect(queue.stats.expired == 1)
        // The main thread comes back: the expired item is dropped, not run.
        await frames.fire()
        let didRun = ran.withLock { $0 }
        #expect(!didRun)
        #expect(queue.stats.executed == 0)
    }

    /// A request already past its deadline when it reaches the queue (an `action.batch`
    /// transaction after a slow one) times out at once and never runs, even when a frame drains
    /// the queue before any timer could fire: its caller is answered `timeout`, so the work must
    /// not happen after all.
    @Test func aRequestPastItsDeadlineOnArrivalNeverRuns() async throws {
        let frames = ManualFrameSource()
        let queue = MainActorWorkQueue(frameSource: frames)
        let ran = Shared(false)
        await #expect(throws: ControlError.self) {
            try await queue.run(method: "action.batch", deadline: .now - .milliseconds(1)) { ran.withLock { $0 = true } }
        }
        #expect(frames.scheduledCount == 0, "nothing was queued")
        #expect(queue.stats.pending == 0)
        await frames.fire()
        #expect(!ran.withLock { $0 })
        #expect(queue.stats.expired == 1)
    }

    /// cx-asb1 tab switch timeline: a control request waited for the next
    /// display frame even on an idle queue (request to run about 6.5 ms of a
    /// 13 ms tab switch). The first request after idle runs on the next main
    /// run loop turn (`scheduleSoon`); work left after a drain still waits
    /// for frames, so a flood stays frame-budgeted.
    @MainActor @Test func aRequestOnAnIdleQueueRunsWithoutWaitingForAFrame() {
        let frames = SoonFrameSource()
        let queue = MainActorWorkQueue(frameSource: frames)
        let reply = Shared<Int?>(nil)
        Task.detached {
            let value = try await queue.run(method: "tab.focus", deadline: .now + .seconds(5)) { 7 }
            reply.withLock { $0 = value }
        }
        // Main run loop turns only; no frame fires.
        let end = ContinuousClock.now + .seconds(3)
        while reply.withLock({ $0 }) == nil, ContinuousClock.now < end {
            _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        #expect(reply.withLock { $0 } == 7, "ran on a main run loop turn without a frame")
        #expect(frames.frameRequests == 0)
    }

    @MainActor @Test func workLeftAfterADrainWaitsForAFrame() {
        let frames = SoonFrameSource()
        // A zero budget runs exactly one item per drain.
        let queue = MainActorWorkQueue(limits: .init(frameBudget: .zero), frameSource: frames)
        let deadline = ContinuousClock.now + .seconds(10)
        for index in 0..<3 {
            Task.detached { _ = try await queue.run(connection: ControlConnectionID(rawValue: 1), method: "w\(index)", deadline: deadline) { index } }
        }
        let end = ContinuousClock.now + .seconds(3)
        // All three are queued before the main run loop turns.
        while queue.stats.pending < 3, ContinuousClock.now < end { usleep(1_000) }
        while queue.stats.executed < 1, ContinuousClock.now < end {
            _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        #expect(queue.stats.executed == 1, "the first item ran without a frame")
        #expect(queue.stats.pending == 2, "the rest waits for frames")
        while queue.stats.pending > 0, ContinuousClock.now < end {
            frames.fire()
            _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        #expect(queue.stats.executed == 3)
    }

    @Test func connectionsAreServedRoundRobin() async throws {
        let frames = ManualFrameSource()
        // A zero budget runs exactly one item per frame.
        let queue = MainActorWorkQueue(limits: .init(frameBudget: .zero), frameSource: frames)
        let order = Shared<[String]>([])
        let deadline = ContinuousClock.now + .seconds(10)
        let flood = ControlConnectionID(rawValue: 1)
        let polite = ControlConnectionID(rawValue: 2)
        let tasks = (0..<5).map { index in
            Task { try await queue.run(connection: flood, method: "flood", deadline: deadline) { order.withLock { $0.append("flood\(index)") } } }
        }
        let waitDeadline119 = ContinuousClock.now + .seconds(60)
        while queue.stats.pending < 5, ContinuousClock.now < waitDeadline119 { await Task.yield() }
        if queue.stats.pending < 5 { Issue.record("timed out after 60 s waiting for: queue.stats.pending < 5") }
        let politeTask = Task { try await queue.run(connection: polite, method: "polite", deadline: deadline) { order.withLock { $0.append("polite") } } }
        let waitDeadline121 = ContinuousClock.now + .seconds(60)
        while queue.stats.pending < 6, ContinuousClock.now < waitDeadline121 { await Task.yield() }
        if queue.stats.pending < 6 { Issue.record("timed out after 60 s waiting for: queue.stats.pending < 6") }
        let waitDeadline122 = ContinuousClock.now + .seconds(60)
        while queue.stats.pending > 0, ContinuousClock.now < waitDeadline122 {
            await frames.fire()
            await Task.yield()
        }
        if queue.stats.pending > 0 { Issue.record("timed out after 60 s waiting for: queue.stats.pending > 0") }
        for task in tasks { try await task.value }
        try await politeTask.value
        let ran = order.withLock { $0 }
        #expect(ran.count == 6)
        // The polite client waits behind at most one flood item, not all five.
        #expect(ran.firstIndex(of: "polite")! <= 1)
    }

    @Test func eachFrameStopsAtTheBudget() async throws {
        let frames = ManualFrameSource()
        let queue = MainActorWorkQueue(limits: .init(frameBudget: .milliseconds(4)), frameSource: frames)
        let deadline = ContinuousClock.now + .seconds(10)
        let tasks = (0..<10).map { index in
            Task { try await queue.run(connection: ControlConnectionID(rawValue: UInt64(index + 1)), method: "w", deadline: deadline) {
                spin(for: .milliseconds(3))
            } }
        }
        let waitDeadline143 = ContinuousClock.now + .seconds(60)
        while queue.stats.pending < 10, ContinuousClock.now < waitDeadline143 { await Task.yield() }
        if queue.stats.pending < 10 { Issue.record("timed out after 60 s waiting for: queue.stats.pending < 10") }
        await frames.fire()
        // 3 ms items against a 4 ms budget: at most two per frame (one if
        // the thread was preempted mid-item).
        #expect((1...2).contains(queue.stats.executed))
        let waitDeadline148 = ContinuousClock.now + .seconds(60)
        while queue.stats.pending > 0, ContinuousClock.now < waitDeadline148 {
            await frames.fire()
            await Task.yield()
        }
        if queue.stats.pending > 0 { Issue.record("timed out after 60 s waiting for: queue.stats.pending > 0") }
        for task in tasks { try await task.value }
        #expect(queue.stats.frames >= 5)
        #expect(queue.stats.executed == 10)
    }

    /// A native menu (`NSMenu.popUp`) tracks in a nested run loop in the
    /// event-tracking mode, often from inside a main-queue callout, where
    /// GCD does not drain the main queue again. The default frame source
    /// must still run queued control requests while the menu is open
    /// (the debug socket answers `not_run` otherwise). Synchronous: the
    /// test body is that callout and runs the nested loop itself.
    @MainActor @Test func runsWhileTheMainRunLoopTracksAMenu() {
        let queue = MainActorWorkQueue()
        let reply = Shared<Int?>(nil)
        Task.detached {
            let value = try await queue.run(method: "debug.remote_browser", deadline: .now + .seconds(5)) { 42 }
            reply.withLock { $0 = value }
        }
        // NSApplication makes the tracking mode a common mode; this headless
        // test process has no NSApplication, so do the same here.
        CFRunLoopAddCommonMode(CFRunLoopGetMain(), CFRunLoopMode(RunLoop.Mode.eventTracking.rawValue as CFString))
        // Keep the tracking mode non-empty, as the menu's own sources do.
        let keepAlive = Timer(timeInterval: 0.01, repeats: true) { _ in }
        RunLoop.main.add(keepAlive, forMode: .eventTracking)
        defer { keepAlive.invalidate() }
        let end = ContinuousClock.now + .seconds(3)
        while reply.withLock({ $0 }) == nil, ContinuousClock.now < end {
            _ = RunLoop.main.run(mode: .eventTracking, before: Date(timeIntervalSinceNow: 0.01))
        }
        #expect(reply.withLock { $0 } == 42)
    }
}

/// State the test shares with queued work. `MainActorWorkQueue.run` takes
/// `@escaping @Sendable` work, and an escaping closure cannot capture a
/// noncopyable local `Atomic` or `Mutex`; a Sendable class that owns one can.
private final class Shared<Value: Sendable>: Sendable {
    private let mutex: Mutex<Value>
    init(_ value: Value) { mutex = Mutex(value) }
    func withLock<R>(_ body: (inout sending Value) -> sending R) -> sending R { mutex.withLock(body) }
}
