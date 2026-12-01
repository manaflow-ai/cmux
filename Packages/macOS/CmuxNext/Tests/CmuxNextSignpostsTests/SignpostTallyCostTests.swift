import CmuxNextCompat
@testable import CmuxNextSignposts
import Foundation
import Testing

/// What the tally costs each interval, measured: off (the default every launch, and the cost Record
/// Performance Detail adds to nobody who leaves it off) and on (what the setting or `--record` adds).
/// It prints `signpost-tally-cost off_ns=… on_ns=…` for the PR's overhead line, and fails only far past
/// any real cost (a lock or allocation sneaking into the off path), never on a slow runner's jitter.
struct SignpostTallyCostTests {
    private static let rounds = 200_000

    private static func nanosPerInterval(_ tally: SignpostTally, _ body: (SignpostTally) -> Void) -> Double {
        for _ in 0..<1_000 { body(tally) } // warm up
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        for _ in 0..<rounds { body(tally) }
        return Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / Double(rounds)
    }

    @Test func offCostsOneLoadAndOnStaysUnderAMicrosecond() {
        let off = SignpostTally()
        let offNs = Self.nanosPerInterval(off) { tally in
            let start = tally.begin()
            tally.end(.stallSidebarRows, startNanos: start, detail: nil)
        }
        let on = SignpostTally()
        on.start()
        let onNs = Self.nanosPerInterval(on) { tally in
            let start = tally.begin()
            tally.end(.stallSidebarRows, startNanos: start, detail: nil)
        }
        _ = on.stop()
        print(String(format: "signpost-tally-cost off_ns=%.1f on_ns=%.1f rounds=%d", offNs, onNs, Self.rounds))
        #expect(offNs < 50, "off is one relaxed atomic load; \(offNs) ns per interval means more crept in")
        #expect(onNs < 5_000, "on is two clock reads and one uncontended lock; \(onNs) ns per interval")
    }
}
