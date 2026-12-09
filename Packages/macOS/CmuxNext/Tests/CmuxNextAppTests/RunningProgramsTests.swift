@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDaemonService
import Testing

/// A close asks each closing terminal what it runs once; its undo toast
/// decision reuses those answers when they cover every terminal it needs.
@MainActor
@Suite struct RunningProgramsTests {
    private actor ConcurrencyProbe {
        let barrier: Int
        var active = 0
        var peak = 0
        var calls = 0
        private var reachedBarrier = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        init(barrier: Int) { self.barrier = barrier }

        func enter() async {
            calls += 1
            active += 1
            if active > peak { peak = active }
            guard !reachedBarrier else { return }
            if active >= barrier {
                reachedBarrier = true
                let pending = waiters
                waiters.removeAll()
                for waiter in pending { waiter.resume() }
                return
            }
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }

        func leave() {
            active -= 1
        }
    }

    private actor CancellationGate {
        let target: Int
        var started = 0
        private var targetWaiter: CheckedContinuation<Void, Never>?
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
        private var released = false

        init(target: Int) { self.target = target }

        func enterAndWait() async {
            started += 1
            if started == target, let waiter = targetWaiter {
                targetWaiter = nil
                waiter.resume()
            }
            guard !released else { return }
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }

        func waitUntilTargetStarted() async {
            guard started < target else { return }
            await withCheckedContinuation { continuation in
                targetWaiter = continuation
            }
        }

        func releaseAll() {
            released = true
            let waiters = releaseWaiters
            releaseWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
    }

    @Test func namesAreUniqueSortedAndSkipShellOnlyTerminals() {
        let asked: RunningPrograms = [SurfaceID(rawValue: 1): "vim", SurfaceID(rawValue: 2): String?.none,
                                      SurfaceID(rawValue: 3): "cargo", SurfaceID(rawValue: 4): "vim"]
        #expect(asked.programNames == ["cargo", "vim"])
    }

    @Test func coversOnlyWhenEveryTerminalWasAsked() {
        let one = TabModel(TabSnapshot(surface: 1)), two = TabModel(TabSnapshot(surface: 2))
        let asked: RunningPrograms = [SurfaceID(rawValue: 1): String?.none]
        #expect(asked.covers([one]))
        #expect(!asked.covers([one, two]))
        #expect(!RunningPrograms().covers([one]))
    }

    @Test func boundedProcessAnswersCapsConcurrencyAndDeduplicates() async {
        let cap = ProcessAnswer.maxConcurrentReads
        let probe = ConcurrencyProbe(barrier: cap)
        let unique = (1...80).map { SurfaceID(rawValue: UInt64($0)) }
        let withDuplicates = unique + Array(unique.prefix(10))
        let answers = await ProcessAnswer.bounded(surfaces: withDuplicates, maxConcurrent: cap) { surface in
            await probe.enter()
            await probe.leave()
            return surface.rawValue.isMultiple(of: 10) ? .program("vim-\(surface.rawValue)") : .program(nil)
        }
        let peak = await probe.peak
        let calls = await probe.calls
        #expect(peak == cap, "in-flight reads must reach and never exceed maxConcurrent=\(cap), saw \(peak)")
        #expect(calls == unique.count, "duplicate surfaces must only be queried once")
        #expect(answers.count == unique.count)
        #expect(answers[SurfaceID(rawValue: 20)] == .program("vim-20"))
        #expect(answers[SurfaceID(rawValue: 21)] == .program(nil))
    }

    @Test func boundedProcessAnswersStopsSpawningAfterCancellation() async {
        let cap = 4
        let gate = CancellationGate(target: cap)
        let surfaces = (1...80).map { SurfaceID(rawValue: UInt64($0)) }

        let task = Task {
            await ProcessAnswer.bounded(surfaces: surfaces, maxConcurrent: cap) { _ in
                await gate.enterAndWait()
                return .noAnswer
            }
        }
        await gate.waitUntilTargetStarted()
        task.cancel()
        await gate.releaseAll()
        let answers = await task.value

        let started = await gate.started
        #expect(started == cap, "cancelling parent task must stop spawning new reads after initial \(cap), saw \(started)")
        #expect(answers.count == cap)

        // A parent task cancelled before `bounded` starts must spawn zero reads.
        let preCancelledGate = CancellationGate(target: 1)
        let startGate = CancellationGate(target: 1)
        let preCancelled = Task {
            await startGate.enterAndWait()
            return await ProcessAnswer.bounded(surfaces: surfaces, maxConcurrent: cap) { _ in
                await preCancelledGate.enterAndWait()
                return .noAnswer
            }
        }
        await startGate.waitUntilTargetStarted()
        preCancelled.cancel()
        await startGate.releaseAll()
        let empty = await preCancelled.value
        #expect(await preCancelledGate.started == 0)
        #expect(empty.isEmpty)
    }
}
