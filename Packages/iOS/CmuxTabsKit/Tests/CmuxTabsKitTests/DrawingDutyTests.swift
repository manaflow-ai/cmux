@testable import CmuxTabsKit
import Testing

/// Grid card pictures drawn back to back held the main thread (11.4 s of 15 s in the 150-tab bench);
/// `DrawingDuty` keeps a drawing loop to its share.
struct DrawingDutyTests {
    @Test func aFifthShareRestsFourTimesTheDrawing() {
        var duty = DrawingDuty(share: 0.2)
        #expect(duty.allows(now: 0))
        duty.drew(from: 10, to: 10.1)
        #expect(!duty.allows(now: 10.49))
        #expect(duty.allows(now: 10.5 + 1e-9))
    }

    @Test func aWholeShareNeverRests() {
        var duty = DrawingDuty(share: 1)
        duty.drew(from: 10, to: 10.1)
        #expect(duty.allows(now: 10.1))
    }

    @Test func overTimeTheLoopTakesItsShare() {
        var duty = DrawingDuty(share: 0.25)
        var now = 0.0, busy = 0.0
        // A loop that asks every 16 ms and draws 100 ms pictures whenever allowed.
        while now < 60 {
            if duty.allows(now: now) {
                duty.drew(from: now, to: now + 0.1)
                busy += 0.1
                now += 0.1
            } else {
                now += 0.016
            }
        }
        #expect(abs(busy / now - 0.25) < 0.02)
    }
}
