import Foundation
#if canImport(os)
import os
#endif
@testable import CmuxNextHostPressure
import Testing

/// A scripted host: acpmux's verdict when it has one, else the local one.
private actor ScriptedSource: HostPressureSource {
    var shared: HostBudgetVerdict?
    var local = ScriptedSource.verdict()
    private(set) var localReads = 0
    /// Each ask for acpmux's verdict: in the app, one `_acpmux/status` call to its daemon.
    private(set) var acpmuxReads = 0

    static func verdict(load: Double = 2, pressure: HostMemoryPressure = .normal, swap: Double = 0) -> HostBudgetVerdict {
        HostBudgetVerdict(host: "gray", cores: 12, load1: load, pressure: pressure, availableRAMFraction: 0.5, swapMBPerMin: swap)
    }

    func set(local: HostBudgetVerdict) { self.local = local }
    func set(shared: HostBudgetVerdict?) { self.shared = shared }
    func acpmuxVerdict() -> HostBudgetVerdict? {
        acpmuxReads += 1
        return shared
    }
    func localVerdict() -> HostBudgetVerdict {
        localReads += 1
        return local
    }
}

@MainActor private final class Delivered {
    var levels: [HostPressureLevel] = []
}

/// The main-actor hops the monitor asked for, held until the test runs them.
private final class Held: Sendable {
    private let work = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
    func add(_ item: @escaping @MainActor @Sendable () -> Void) { work.withLock { $0.append(item) } }
    func take() -> [@MainActor @Sendable () -> Void] { work.withLock { items in defer { items = [] }; return items } }
}

/// The monitor escalates normal, warning, critical and back, telling the main
/// actor only when the level changes, and stops cleanly.
struct HostPressureMonitorTests {
    private func changes() -> (AsyncStream<HostPressureLevel>, HostPressureMonitor.Change) {
        let (stream, continuation) = AsyncStream<HostPressureLevel>.makeStream()
        return (stream, { level, _ in continuation.yield(level) })
    }

    @Test func itEscalatesAndCalmsDown() async {
        let source = ScriptedSource()
        let monitor = HostPressureMonitor(source: source, calmSamples: 2, ticks: false)
        let (stream, onChange) = changes()
        var levels = stream.makeAsyncIterator()
        await monitor.start(onChange: onChange)

        await monitor.read()
        #expect(await monitor.level == .normal)
        await source.set(local: ScriptedSource.verdict(load: 10))
        await monitor.read()
        #expect(await levels.next() == .warning)
        await monitor.memoryPressureChanged(.critical)
        #expect(await levels.next() == .critical)

        // The normal event and the read it brings are two calm samples: the level falls to the load's warning.
        await monitor.memoryPressureChanged(.normal)
        #expect(await levels.next() == .warning)
        await source.set(local: ScriptedSource.verdict())
        await monitor.read()
        #expect(await monitor.level == .warning, "one calm read of two dropped the level")
        await monitor.read()
        #expect(await levels.next() == .normal)
        await monitor.stop()
    }

    /// A start whose caller already stopped wanting it (checked on the actor) starts nothing.
    @Test func aStartNoLongerWantedStartsNothing() async {
        let monitor = HostPressureMonitor(source: ScriptedSource())
        await monitor.start(while: { false }) { _, _ in }
        #expect(await !monitor.isRunning)
        await monitor.start(while: { true }) { _, _ in }
        #expect(await monitor.isRunning)
        await monitor.stop()
        #expect(await !monitor.isRunning)
    }

    @Test func acpmuxsVerdictWinsOverTheLocalOne() async {
        let source = ScriptedSource()
        await source.set(shared: ScriptedSource.verdict(load: 13, swap: 100))
        let monitor = HostPressureMonitor(source: source, ticks: false)
        await monitor.start { _, _ in }
        await monitor.read()
        #expect(await monitor.level == .critical)
        #expect(await source.localReads == 0)
        await monitor.stop()
    }

    @Test func theEventPressureBeatsTheSampledOne() async {
        let source = ScriptedSource()
        let monitor = HostPressureMonitor(source: source, ticks: false)
        await monitor.start { _, _ in }
        await monitor.memoryPressureChanged(.warn)
        await monitor.read()
        #expect(await monitor.verdict?.pressure == .warn)
        #expect(await monitor.level == .warning)
        await monitor.stop()
    }

    @Test func aStoppedMonitorAppliesNothing() async {
        let source = ScriptedSource()
        await source.set(local: ScriptedSource.verdict(pressure: .critical))
        let monitor = HostPressureMonitor(source: source, ticks: false)
        await monitor.start { _, _ in }
        await monitor.stop()
        await monitor.read()
        await monitor.memoryPressureChanged(.critical)
        #expect(await monitor.level == .normal)
        #expect(await !monitor.isRunning)
    }

    /// A level change still waiting for the main actor is dropped once stop() ends its run,
    /// and delivered when the run goes on.
    @MainActor @Test(arguments: [true, false]) func aChangeQueuedBeforeStopIsDropped(stops: Bool) async {
        let source = ScriptedSource()
        await source.set(local: ScriptedSource.verdict(pressure: .critical))
        let held = Held()
        let monitor = HostPressureMonitor(source: source, ticks: false) { held.add($0) }
        let delivered = Delivered()
        await monitor.start { level, _ in delivered.levels.append(level) }
        await monitor.read()
        if stops { await monitor.stop() }
        let queued = held.take()
        #expect(queued.count == 1)
        queued.forEach { $0() }
        #expect(delivered.levels == (stops ? [] : [.critical]))
        await monitor.stop()
    }

    /// A hop from a run that stop() ended applies nothing to the next run.
    @Test func aHopFromAnEndedRunIsIgnored() async {
        let source = ScriptedSource()
        let monitor = HostPressureMonitor(source: source, ticks: false)
        await monitor.start { _, _ in }
        let ended = await monitor.generation
        await monitor.stop()
        await monitor.start { _, _ in }
        await monitor.read()
        await monitor.memoryPressureChanged(.critical, generation: ended)
        await source.set(local: ScriptedSource.verdict(pressure: .critical))
        await monitor.read(generation: ended)
        #expect(await monitor.level == .normal)
        await monitor.memoryPressureChanged(.critical, generation: await monitor.generation)
        #expect(await monitor.level == .critical)
        await monitor.stop()
    }

    /// The monitor read the host every 15 s (2 s leeway) for as long as a window was open: each read woke the idle
    /// app and asked its acpmux for `_acpmux/status`, so both woke every 15 s with nothing to do (cmux20-bench
    /// 2026-12-02: the app and both daemons woke together in a burst every 30 s of a 3-minute idle). Pressure is
    /// event-driven now: one read when it starts, then only on a memory pressure event or an explicit refresh.
    @Test func anIdleMonitorHasNoTimerAndAsksTheDaemonNothing() async throws {
        let source = ScriptedSource()
        await source.set(shared: ScriptedSource.verdict())
        let monitor = HostPressureMonitor(source: source)
        await monitor.start { _, _ in }
        defer { Task { await monitor.stop() } }
        #expect(await !monitor.hasRepeatingTimer, "the monitor reads the host on a repeating timer")
        try await Task.sleep(for: .milliseconds(300))
        let asked = await source.acpmuxReads
        #expect(asked <= 1, "the monitor asked acpmux \(asked) times as it started")
        try await Task.sleep(for: .seconds(1))
        #expect(await source.acpmuxReads == asked, "an idle monitor asked acpmux again with no event")
    }

    /// With no timer, a memory pressure event is what reads the host again: the verdict it applies has the load and
    /// swap of that moment, not of the start.
    @Test func aMemoryPressureEventReadsTheHostAgain() async {
        let source = ScriptedSource()
        let monitor = HostPressureMonitor(source: source, ticks: false)
        await monitor.start { _, _ in }
        await monitor.read()
        await source.set(local: ScriptedSource.verdict(load: 10))
        let before = await source.localReads
        await monitor.memoryPressureChanged(.warn)
        await monitor.settled()
        #expect(await source.localReads == before + 1, "a memory pressure event did not read the host")
        #expect(await monitor.verdict?.load1 == 10)
        #expect(await monitor.verdict?.pressure == .warn, "the event's own level lost to the sampled one")
        await monitor.stop()
    }

    @Test func theRealSourcesStartAndStop() async {
        let monitor = HostPressureMonitor(source: ScriptedSource())
        await monitor.start { _, _ in }
        #expect(await monitor.isRunning)
        await monitor.stop()
        #expect(await !monitor.isRunning)
    }
}
