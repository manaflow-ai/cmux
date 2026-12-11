@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct MotionClockSettlementTests {
    private final class Counter: MotionAnimating {
        let stopAt: Int?
        var steps: [Double] = []

        init(stopAt: Int?) { self.stopAt = stopAt }

        func motionStep(_ dt: Double) -> Bool {
            steps.append(dt)
            return stopAt.map { steps.count < $0 } ?? true
        }
    }

    @Test(arguments: [1, 3, 600])
    func stopsAtTheFirstRestingStep(expected: Int) {
        let counter = Counter(stopAt: expected == 600 ? nil : expected)
        counter.motionSettle()
        #expect(counter.steps.count == expected)
        #expect(counter.steps.allSatisfy { $0 == 1.0 / 30.0 })
    }
}
