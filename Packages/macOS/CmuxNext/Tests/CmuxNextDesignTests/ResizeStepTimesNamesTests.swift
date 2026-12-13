#if DEBUG || CMUX_BENCH_HOOKS // a Release build keeps no step times
@testable import CmuxNextDesign
import Testing

/// The resize step times' bookkeeping on the main thread's hot path: a phase list trims in chunks (an append never
/// shifts it) while its report reads the last ``ResizeStepTimes/capacity`` steps, and the names built from a step's
/// kind or a view's content type are made once.
@MainActor
struct ResizeStepTimesNamesTests {
    private struct TerminalPane {}

    @Test func aPhaseListTrimsInChunksAndReportsTheLastCapacity() throws {
        var times = ResizeStepTimes()
        let capacity = ResizeStepTimes.capacity
        for index in 0..<(2 * capacity - 1) { times.record("set_frame", ms: Double(index)) }
        #expect(times.phases["set_frame"]?.count == 2 * capacity - 1, "no trim before twice the capacity")
        let report = try #require(times.report()["set_frame"])
        #expect(report["steps"] as? Int == capacity && report["max_ms"] as? Double == Double(2 * capacity - 2))
        times.record("set_frame", ms: 0)
        #expect(times.phases["set_frame"]?.count == capacity, "trimmed back to the capacity at twice it")
    }

    @Test func aContentTypesPhaseNameIsTheTypeAndNoneForNil() {
        let name = ResizeStepTimes.typePhase("pane_content", TerminalPane())
        #expect(name == "pane_content.TerminalPane")
        #expect(ResizeStepTimes.typePhase("pane_content", TerminalPane()) == name)
        #expect(ResizeStepTimes.typePhase("pane_content", nil) == "pane_content.none")
    }
}
#endif
