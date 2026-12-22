import Foundation
import Testing
@testable import CmuxRemoteLayerWire

/// The latency trace's times are read against each other across cmux and a helper, and against an input event's own
/// time (`ev`, `NSEvent.timestamp`): all of them must count on one clock, the one `ProcessInfo.systemUptime` and
/// `NSEvent.timestamp` count on.
@Suite("Latency trace")
struct RemoteLayerLatencyTraceTests {
    @Test func theTraceCountsOnTheClockInputEventsCarry() {
        let before = ProcessInfo.processInfo.systemUptime
        let traced = Double(RemoteLayerLatencyTrace.now()) / 1e9
        let after = ProcessInfo.processInfo.systemUptime
        // A millisecond either side: the two reads are the same clock, apart only by rounding to nanoseconds.
        #expect(traced >= before - 0.001 && traced <= after + 0.001, "trace \(traced) s, uptime \(before)...\(after) s")
    }

    @Test func theTraceNeverRunsBackwards() {
        var last = RemoteLayerLatencyTrace.now()
        for _ in 0..<1_000 {
            let next = RemoteLayerLatencyTrace.now()
            #expect(next >= last)
            last = next
        }
    }

    /// Marking with nobody reading (no `log stream`, no Instruments) is what every pane does on every click.
    @Test func markingWithNobodyReadingReturns() {
        RemoteLayerLatencyTrace.mark("test.hop")
        RemoteLayerLatencyTrace.mark("test.hop", seq: 7, event: ProcessInfo.processInfo.systemUptime)
    }
}
