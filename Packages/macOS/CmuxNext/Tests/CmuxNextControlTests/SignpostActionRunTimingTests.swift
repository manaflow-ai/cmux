import CoreFoundation
@testable import CmuxNextActions
import CmuxNextControl
import Testing

/// Commit-boundary timing via ``SignpostActionRunTiming`` into ``ActionBudgetMonitor``.
@MainActor
@Suite(.serialized) struct SignpostActionRunTimingTests {
    private func pollingTurn() {
        let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 3_600, 0, 0, 0) { _ in }
        CFRunLoopAddTimer(CFRunLoopGetMain(), timer, .defaultMode)
        _ = CFRunLoopRunInMode(.defaultMode, 0, false)
        CFRunLoopTimerInvalidate(timer)
    }

    /// The registry's run is recorded by the App's timing at the end of the commit after it, with
    /// its entrypoint: nothing is recorded before the turn ends.
    @Test func aRegistryRunIsRecordedAtItsCommitBoundary() async throws {
        let monitor = ActionBudgetMonitor(budget: .zero)
        let registry = ActionRegistry(catalog: [], runTiming: SignpostActionRunTiming(monitor: monitor))
        var ran = 0
        registry.register(Action(id: "test.run", title: "Run") { ran += 1 })
        var slow = monitor.samples(everyRun: false).makeAsyncIterator()
        #expect(registry.perform("test.run", invocation: ActionInvocation(origin: .mcp)))
        #expect(ran == 1)
        #expect(monitor.runCount == 0, "recorded before the commit")
        pollingTurn()
        #expect(monitor.runCount == 1)
        let sample = try #require(await slow.next())
        #expect(sample.id == "test.run")
        #expect(sample.entrypoint == .mcp)
        #expect(sample.outcome == .committed)
        #expect(sample.inputAgeMilliseconds == -1)
        #expect(sample.startUptimeNanos > 0)
    }

    /// A refused run does no work and records nothing, as for the signposts.
    @Test func aRefusedRunIsNotRecorded() {
        let monitor = ActionBudgetMonitor()
        let registry = ActionRegistry(catalog: [], runTiming: SignpostActionRunTiming(monitor: monitor))
        registry.register(Action(id: "test.off", title: "Off", isEnabled: { false }) {})
        #expect(!registry.perform("test.off"))
        pollingTurn()
        #expect(monitor.runCount == 0)
    }

    @Test func bindingAnActionInternsItOnce() {
        let monitor = ActionBudgetMonitor()
        let registry = ActionRegistry(catalog: [], runTiming: SignpostActionRunTiming(monitor: monitor))
        registry.register(Action(id: "test.a", title: "A") {})
        registry.register(Action(id: "test.b", title: "B") {})
        let a = registry.action(for: "test.a")?.timingIndex
        #expect(a != nil && a != 0)
        #expect(a != registry.action(for: "test.b")?.timingIndex)
        registry.register(Action(id: "test.a", title: "A again") {})
        #expect(registry.action(for: "test.a")?.timingIndex == a, "a rebind took a new index")
    }
}
