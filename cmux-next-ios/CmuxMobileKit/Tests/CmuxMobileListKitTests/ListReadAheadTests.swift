import CmuxMobileListKit
import Testing

/// The read-ahead lead (rule 2): at 2,400 pt/s a read goes out at least 1 s before the reader
/// reaches the end of what is loaded.
@Suite struct ListReadAheadTests {
    @Test func aFlingAt2400PointsASecondReadsAtLeastOneSecondAhead() {
        let ahead = ListReadAhead()
        for latency in [0.0, 0.01, 0.05, 0.2, 0.5] {
            let lead = ahead.leadPoints(speed: 2_400, readLatency: latency)
            #expect(lead >= 2_400, "latency \(latency): lead \(lead)")
            #expect(lead / 2_400 >= 1)
            // The read lands before the reader gets there.
            #expect(lead / 2_400 >= latency)
        }
        // Either way of scrolling.
        #expect(ahead.leadPoints(speed: -2_400, readLatency: 0.05) == ahead.leadPoints(speed: 2_400, readLatency: 0.05))
    }

    @Test func aSlowReadWidensTheLead() {
        let ahead = ListReadAhead()
        // A 0.8 s read at 2,400 pt/s: twice its time, 1.6 s ahead.
        #expect(abs(ahead.leadPoints(speed: 2_400, readLatency: 0.8) - 3_840) < 0.001)
    }

    @Test func aListAtRestStillReadsTwoScreensAhead() {
        let ahead = ListReadAhead()
        #expect(ahead.leadPoints(speed: 0, readLatency: 0.05) == 1_600)
        #expect(ahead.shouldRead(distance: 1_500, speed: 0, readLatency: 0.05))
        #expect(!ahead.shouldRead(distance: 1_700, speed: 0, readLatency: 0.05))
        #expect(ahead.shouldRead(distance: 2_300, speed: 2_400, readLatency: 0.05))
        #expect(!ahead.shouldRead(distance: 2_500, speed: 2_400, readLatency: 0.05))
    }

    @Test func theLatencyEstimateTakesASlowReadAtOnceAndEasesDown() {
        var latency = ListReadLatency(initial: 0.05)
        latency.record(0.4)
        #expect(latency.seconds == 0.4)
        latency.record(0.0)
        #expect(abs(latency.seconds - 0.3) < 1e-9)
        #expect(latency.samples == 2)
    }
}
