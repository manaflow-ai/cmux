import Testing
@testable import CmuxMobileLive

/// What the link does once it hears its Mac is back on signaling (``LinkMachine/Event/macSignaled``),
/// in the two states of the 2026-12-12 run (``PresenceListenerDialingTests``): a dial in flight whose
/// offer went out before the Mac was back, and a retry waiting out its backoff. These rules were
/// right before that run, and one-dial (#81397) did not change them (it only keeps a redial that
/// already landed beside a kept link); the run never heard the Mac, so they never ran.
@Suite struct LinkMacReturnsTests {
    private static let studio = LinkMachine.Target(macID: "m1", name: "Studio", isOnline: true)

    /// Dials that fail until the machine waits out a backoff step.
    private static func machineWaiting() -> LinkMachine {
        var machine = LinkMachine(transport: .wireGuard)
        machine.holdsLandedDial = true
        _ = machine.handle(.target(studio))
        while case .connecting = machine.phase {
            _ = machine.handle(.dialFailed(generation: machine.generation, reason: "signaling"))
        }
        return machine
    }

    @Test func aStaleDialInFlightIsRacedAndTheNewOneIsTheLink() {
        var machine = Self.machineWaiting()
        // The retry is due: this dial's offer goes out before the Mac is back.
        _ = machine.handle(.retryDue(generation: machine.generation))
        let stale = machine.generation
        guard case .connecting = machine.phase else { Issue.record("not dialing"); return }
        // The Mac is back.
        #expect(machine.handle(.macSignaled) == [.dial(generation: stale + 1, macID: "m1", transport: .wireGuard)])
        #expect(machine.racing == stale, "the dial in flight may still land")
        _ = machine.handle(.dialSucceeded(generation: stale + 1, path: .direct))
        #expect(machine.phase == .connected(.wireGuard, .direct, rttMillis: nil))
        // The stale dial's timeout, 25 s after it started: nothing.
        #expect(machine.handle(.dialFailed(generation: stale, reason: "timeout")) == [])
        #expect(machine.phase == .connected(.wireGuard, .direct, rttMillis: nil))
    }

    @Test func aRetryWaitIsNotServed() {
        var machine = Self.machineWaiting()
        guard case .waiting = machine.phase else { Issue.record("not waiting"); return }
        let before = machine.generation
        #expect(machine.handle(.macSignaled) == [.dial(generation: before + 1, macID: "m1", transport: .wireGuard)])
        guard case .connecting = machine.phase else { Issue.record("not dialing"); return }
    }
}
