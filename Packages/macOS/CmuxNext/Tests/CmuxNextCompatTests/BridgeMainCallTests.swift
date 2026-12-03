#if (DEBUG || CMUX_BLOCKING_CHECKS) && canImport(Darwin) // the meter it tests is compiled only with the detector
@testable import CmuxNextCompat
import Darwin
import Foundation
import Testing

/// RFD 0226's runtime meter: a bridge call over 1 ms on the main thread is recorded under its op name for
/// `debug.blocking`; a fast call, or any call off the main thread, is not. Each test binds its own table.
@Suite(.serialized)
struct BridgeMainCallTests {
    @Test func aSlowMainThreadCallIsRecordedUnderItsOp() async {
        let blocking = BlockingViolationTable(startsDrain: false)
        let table = blocking.bridge
        await BlockingViolationTable.$scoped.withValue(blocking) {
            await MainActor.run {
                bridgeCall("home.inbox.sections") { usleep(3_000) }
                bridgeCall("home.inbox.sections") { usleep(3_000) }
            }
        }
        let calls = BlockingDetector(table: blocking).bridgeCalls
        #expect(calls.map(\.op) == ["home.inbox.sections"])
        #expect(calls.first?.slowCalls == 2)
        #expect((calls.first?.maxNanos ?? 0) >= BridgeMainCalls.slowNanos)
    }

    @Test func aFastCallIsNotRecordedAndItsNameIsNeverBuilt() async {
        let blocking = BlockingViolationTable(startsDrain: false)
        let table = blocking.bridge
        let named = NameCount()
        await BlockingViolationTable.$scoped.withValue(blocking) {
            await MainActor.run {
                for _ in 0..<1_000 {
                    bridgeCall({ named.count += 1; return "design.tokens" }()) { 1 + 1 }
                }
            }
        }
        #expect(table.calls.isEmpty)
        #expect(await MainActor.run { named.count } == 0)
    }

    /// Counts how often a call's name was built (main thread only).
    @MainActor private final class NameCount { var count = 0 }

    @Test func aSlowCallOffTheMainThreadIsNotRecorded() async {
        let blocking = BlockingViolationTable(startsDrain: false)
        let table = blocking.bridge
        await BlockingViolationTable.$scoped.withValue(blocking) {
            await Task.detached { bridgeCall("sidebar.apply") { usleep(3_000) } }.value
        }
        #expect(table.calls.isEmpty)
    }

    @Test func resetZeroesCountsAndOpsPastTheLimitOverflow() {
        let table = BridgeMainCallTable()
        for index in 0..<(BridgeMainCalls.opLimit + 3) { table.record("op.\(index)", nanos: 2_000_000) }
        #expect(table.calls.count == BridgeMainCalls.opLimit)
        #expect(table.overflow == 3)
        table.resetCounts()
        #expect(table.calls.isEmpty)
        #expect(table.overflow == 0)
    }
}
#endif
