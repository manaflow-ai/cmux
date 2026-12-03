import Foundation
@testable import CmuxNextCloud
import Testing

/// Live NIGHTLY, 2026-12-03: a Move to Cloud held nothing in ``CloudStartGate``, so the app's automatic machine update
/// restarted the new machine's daemon and acpmux under the move (the copy failed "machine daemon closed the connection",
/// the carry `transfer.unknown`) or right after it (the moved chat's first turn failed "Socket not connected" on its
/// folder, and it never replied). The update answers busy while `gate.contains` the machine; RED before: no move entered.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct CloudMoveHoldTests {
    @Test func aMoveHoldsItsMachinesAndTheLandingOneThroughTheFirstTurn() {
        var clock = ContinuousClock.now
        let gate = CloudStartGate(now: { clock })
        let move = CloudMoveHold(gate)
        move.hold("vm-from") // Move to Another Machine: the machine the chat leaves
        move.hold("vm-to") // before the target's connect, whose handshake offers the update
        move.hold("vm-to")
        #expect(gate.contains("vm-from") && gate.contains("vm-to"), "the copy and the carry run with no restart")
        move.land("vm-to")
        #expect(gate.contains("vm-from"), "a landed move holds every machine until it ends")
        move.end()
        #expect(!gate.contains("vm-from"), "the machine the chat left updates once the move ended")
        #expect(gate.contains("vm-to"), "the moved chat's first turn runs on the daemon it landed on")
        clock += CloudStartGate.firstTurnHold
        #expect(!gate.contains("vm-to"), "then the update runs")
    }

    @Test func aMoveThatStoppedOrLandedElsewhereHoldsNothingAfterIt() {
        let gate = CloudStartGate()
        let stopped = CloudMoveHold(gate)
        stopped.hold("vm-2")
        stopped.end()
        #expect(!gate.contains("vm-2"), "a move that stopped holds nothing after it")
        let other = CloudMoveHold(gate)
        other.hold("vm-3")
        other.land("vm-4")
        other.end()
        #expect(!gate.contains("vm-3") && !gate.contains("vm-4"), "only a machine the move held is held after it")
    }

    @Test func aMoveLeavesAStartsHoldOnTheSameMachine() {
        let gate = CloudStartGate()
        gate.enter("vm-1") // a composer's start on the same machine
        let move = CloudMoveHold(gate)
        move.hold("vm-1")
        move.end()
        #expect(gate.contains("vm-1"), "the start's own hold stays until it leaves")
        gate.leave("vm-1")
        #expect(!gate.contains("vm-1"))
    }
}
