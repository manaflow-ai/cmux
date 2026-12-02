import Testing
import CmuxNextCloud

/// Run 46388784392 (Cloud MVP readback): the server answered plan pro, the app held plan_id nil with
/// no read error, because each refresh's newer plan read dropped the one before it.
struct CloudPlanReadOrderTests {
    @Test func anOlderReadLandsWhileANewerOneIsStillInFlight() {
        var order = CloudPlanReadOrder()
        let first = order.ask()
        let second = order.ask()
        let firstLanded = order.land(first)
        let secondLanded = order.land(second)
        #expect(firstLanded)
        #expect(secondLanded)
    }

    @Test func overlappingReadsNeverStarve() {
        var order = CloudPlanReadOrder()
        var turn = order.ask()
        var landed = 0
        for _ in 0..<20 {
            let next = order.ask() // the next refresh asks before this answer comes back
            if order.land(turn) { landed += 1 }
            turn = next
        }
        #expect(landed == 20)
    }

    @Test func aLateOlderAnswerDoesNotReplaceANewerOne() {
        var order = CloudPlanReadOrder()
        let first = order.ask()
        let second = order.ask()
        let secondLanded = order.land(second)
        let firstLanded = order.land(first)
        #expect(secondLanded)
        #expect(!firstLanded)
        #expect(!order.mayFail(first))
        let third = order.ask()
        #expect(order.mayFail(third))
    }
}
