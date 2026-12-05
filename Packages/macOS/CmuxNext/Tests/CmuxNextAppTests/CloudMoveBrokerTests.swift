import CmuxNextCloudPlace
import Foundation
import Testing

/// The app's half of a move to Cloud's placement (``CloudMoveBroker``): it asks acpmux and obeys;
/// the rules are Rust's (`placement/move_place.rs`, its own tests).
struct CloudMoveBrokerTests {
    private func data(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }

    @Test func asksForTheNamedMachineOrANewOne() {
        let named = CloudMoveBroker.params(machine: "m1", title: "box")
        #expect(named["to"] as? String == "cloud")
        #expect(named["machine"] as? String == "m1")
        #expect(named["title"] as? String == "box")
        #expect(named["hubHealth"] as? Bool == false)
        let new = CloudMoveBroker.params(machine: nil, title: nil)
        #expect(new["machine"] == nil && new["title"] == nil)
    }

    @Test func aRefusedAnswerStopsTheMoveWithItsReason() throws {
        let refused = try data(["to": "cloud", "go": false, "refused": "held: box: paused", "why": "held: box: paused"])
        #expect(CloudMoveBroker.refusal(refused) == "held: box: paused")
    }

    @Test func aGoOrAnOlderDaemonsAnswerLetsTheMoveGo() throws {
        #expect(CloudMoveBroker.refusal(try data(["to": "cloud", "go": true, "pick": "m1"])) == nil)
        // An older daemon placed a fleet host and knows no `to`: the move keeps its own pick.
        #expect(CloudMoveBroker.refusal(try data(["pick": "host-1", "why": "room"])) == nil)
        #expect(CloudMoveBroker.refusal(Data("not json".utf8)) == nil)
    }
}
