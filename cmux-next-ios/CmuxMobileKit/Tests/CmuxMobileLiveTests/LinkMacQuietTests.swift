import Testing
@testable import CmuxMobileLive

/// A `presence` frame that says the linked Mac went quiet (`online: true, awake: false`: its
/// signaling socket is still open, the service heard no ping for 45 s) is not the Mac coming
/// back. On 2026-12-13 (verify/T3b) such a frame restarted a dial in flight while the Mac's host
/// was still stopped: a third dial 4.0 s after the silent retry, 7 to 8 s before the Mac
/// returned, in 3 of 3 runs where the host had pinged before it stopped.
@Suite struct LinkMacQuietTests {
    private static let studio = LinkMachine.Target(macID: "m1", name: "Studio", isOnline: true)

    private static func dials(_ effects: [LinkMachine.Effect]) -> Int {
        effects.filter { if case .dial = $0 { true } else { false } }.count
    }

    private static func connected() -> LinkMachine {
        var machine = LinkMachine(transport: .wireGuard)
        machine.holdsLandedDial = true
        _ = machine.handle(.target(studio))
        _ = machine.handle(.dialSucceeded(generation: machine.generation, path: .direct))
        return machine
    }

    @Test func aQuietFrameIsNotTheMacComingBack() {
        #expect(LinkMachine.presenceEvent(online: true, awake: false) == .macQuiet)
        #expect(LinkMachine.presenceEvent(online: true, awake: true) == .macSignaled)
        // No verdict (a host that never pinged, a socket that just connected): as before.
        #expect(LinkMachine.presenceEvent(online: true, awake: nil) == .macSignaled)
        #expect(LinkMachine.presenceEvent(online: false, awake: nil) == nil)
        #expect(LinkMachine.presenceEvent(online: false, awake: false) == nil)
    }

    /// The run's sequence: three short stalls (a probe goes unanswered, a redial starts beside the
    /// kept link, the kept link answers and the redial is dropped), then a long one in which the
    /// service says the Mac went quiet while the silent retry is in flight.
    @Test func aLongStallAfterShortOnesDialsOnlyByDesign() {
        var machine = Self.connected()
        for _ in 0..<3 {
            let kept = machine.generation
            #expect(machine.handle(.probeFailed(generation: kept, reason: "timeout"))
                == [.keepStandby, .dial(generation: kept + 1, macID: "m1", transport: .wireGuard)])
            #expect(machine.handle(.standbyAlive(generation: kept, path: .direct, rttMillis: 1)) == [.promoteStandby(generation: kept + 2)])
            #expect(machine.phase.isConnected)
        }
        // The long stall: the redial beside the kept link, which then times out its keepalive.
        let kept = machine.generation
        var dials = Self.dials(machine.handle(.probeFailed(generation: kept, reason: "timeout")))
        _ = machine.handle(.standbySettled(generation: kept))
        _ = machine.handle(.standbyLost(generation: kept))
        // The redial's 25 s timeout: the one silent retry.
        dials += Self.dials(machine.handle(.dialFailed(generation: machine.generation, reason: "timeout")))
        #expect(machine.phase == .connecting(.wireGuard, attempt: 2))
        let retry = machine.generation
        // The service: the Mac's socket is open and has gone quiet.
        if let event = LinkMachine.presenceEvent(online: true, awake: false) { dials += Self.dials(machine.handle(event)) }
        #expect(dials == 2, "the redial and its silent retry; a quiet Mac starts no dial")
        #expect(machine.generation == retry)
        #expect(machine.racing == nil)
        // The Mac is back on signaling: the designed restart, racing the retry.
        guard let back = LinkMachine.presenceEvent(online: true, awake: true) else { Issue.record("no event"); return }
        let restarted = machine.handle(back)
        #expect(restarted == [.dial(generation: retry + 1, macID: "m1", transport: .wireGuard)])
        #expect(machine.racing == retry)
    }

    @Test func aQuietFrameLeavesARetryWaitToItsBackoff() {
        var machine = Self.connected()
        _ = machine.handle(.linkDropped(generation: machine.generation, reason: "closed"))
        while case .connecting = machine.phase {
            _ = machine.handle(.dialFailed(generation: machine.generation, reason: "timeout"))
        }
        guard case .waiting = machine.phase else { Issue.record("not waiting"); return }
        let before = machine.generation
        guard let quiet = LinkMachine.presenceEvent(online: true, awake: false) else { Issue.record("no event"); return }
        let effects = machine.handle(quiet)
        #expect(effects == [])
        #expect(machine.generation == before)
        guard case .waiting = machine.phase else { Issue.record("left its backoff"); return }
    }

    /// Unchanged: any presence frame for a Mac the phone is linked to probes the link.
    @Test func aQuietFrameStillProbesALiveLink() {
        var machine = Self.connected()
        let generation = machine.generation
        guard let quiet = LinkMachine.presenceEvent(online: true, awake: false) else { Issue.record("no event"); return }
        let effects = machine.handle(quiet)
        #expect(effects == [.quickProbe(generation: generation)])
        #expect(machine.phase.isConnected)
    }
}
