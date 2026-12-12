@testable import CmuxNextDesign
import Testing

/// `perf.drive.keys`' schedule, without a display (goal key-to-glyph-at-1m-under-duress).
@Suite struct PerfKeyDrivePlanTests {
    @Test func lettersThenAsManyDeletesAtThePace() {
        var plan = KeyDrivePlan(count: 3, interval: 0.1)
        var keys: [KeyDrivePlan.Key] = []
        for _ in 0..<120 where !plan.isDone { keys += plan.advance(by: 1.0 / 60) }
        #expect(keys == [.letter("a"), .letter("b"), .letter("c"), .delete, .delete, .delete])
        #expect(plan.isDone)
    }

    @Test func theFirstKeyGoesOnTheFirstFrame() {
        var plan = KeyDrivePlan(count: 2, interval: 0.5)
        #expect(plan.advance(by: 1.0 / 60) == [.letter("a")])
        #expect(plan.advance(by: 1.0 / 60).isEmpty)
    }

    @Test func aLateFrameSendsEveryKeyThatCameDue() {
        var plan = KeyDrivePlan(count: 4, interval: 0.05)
        _ = plan.advance(by: 0.2)
        #expect(plan.advance(by: 0.01) == [.letter("b"), .letter("c"), .letter("d"), .delete])
    }

    @Test func onlyLowercaseLettersWithKeyCodes() {
        for letter in KeyDrivePlan.alphabet { #expect(KeyDrivePlan.keyCodes[letter] != nil) }
    }
}
