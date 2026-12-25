import QuartzCore
import Testing

/// Planted for a probe run: the first suite never ends, the two after it must still run.
@MainActor @Suite struct PlantedAHangTests {
    @Test func holdsTheMainThreadForGood() {
        CATransaction.flush()
        while true { sleep(1) }
    }
}

@MainActor @Suite struct PlantedBGoodTests {
    @Test func runsAfterTheHang() { CATransaction.flush() }
}

@MainActor @Suite struct PlantedCGoodTests {
    @Test func runsAfterTheHangToo() { CATransaction.flush() }
}
