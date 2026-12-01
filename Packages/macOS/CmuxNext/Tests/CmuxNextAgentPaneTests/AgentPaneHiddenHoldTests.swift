import Foundation
import CmuxNextCompat
import Testing
@testable import CmuxNextAgentPane

/// A chat pane nobody can see gets no bridge call for a streaming turn: each call woke its page's
/// web process. Leo's running nightly (2026-10-21) had one hidden chat take 148 calls and 109
/// web-process sleep and wake cycles in two minutes, at the 0.25 s hidden interval. What its
/// page waits on still goes: a reply, `_acpmux/prompt_accepted`, a turn's end, the close and a backlog.
@Suite(.serialized)
@MainActor
struct AgentPaneHiddenHoldTests {
    typealias Rig = AgentPaneHiddenPacingTests.Rig

    @Test func aHiddenPaneStreamingATurnGetsNoCallUntilItShows() {
        let rig = Rig(hidden: true)
        // Two seconds of a streaming turn: frames every 62.5 ms, and any deadline the pacer sets.
        for _ in 0..<32 {
            rig.arrive()
            rig.clock += 0.0625
            rig.deadline.fire()
            rig.pacer.delivered()
        }
        #expect(rig.calls == 0, "a hidden pane's page was called \(rig.calls) times for a streaming turn")
        // Shown: the held frames go at once, in one call.
        rig.hidden = false
        rig.pacer.visibilityChanged()
        #expect(rig.calls == 1)
    }

    /// The transport leaves other chats' rows out while nobody sees the pane (AcpmuxPaneSocket.setAsleep):
    /// the pacer tells it each change of sight its probe sees, once per change.
    @Test func thePacerTellsEachChangeOfSightOnce() {
        let rig = Rig(hidden: true)
        var told: [Bool] = []
        rig.pacer.onSightChange = { told.append($0.unseen) }
        rig.pacer.reportSight()
        rig.pacer.visibilityChanged()
        #expect(told == [true])
        rig.hidden = false
        rig.pacer.visibilityChanged()
        rig.pacer.visibilityChanged()
        #expect(told == [true, false])
        rig.hidden = true
        rig.pacer.visibilityChanged()
        #expect(told == [true, false, true])
    }

    @Test func heldFramesGoWhenThePaneShows() {
        let rig = Rig(hidden: true)
        rig.arrive()
        rig.arrive()
        #expect(rig.calls == 0)
        // Still hidden: a probe report changes nothing.
        rig.pacer.visibilityChanged()
        #expect(rig.calls == 0)
        rig.hidden = false
        rig.pacer.visibilityChanged()
        #expect(rig.calls == 1)
        #expect(!rig.pacer.held)
    }

    @Test func framesThePageWaitsOnTakeTheHeldStreamAlong() {
        let rig = Rig(hidden: true)
        rig.arrive()
        #expect(rig.calls == 0)
        // A reply arrives behind the held updates: one call takes them all.
        rig.arrive(urgent: true)
        #expect(rig.calls == 1)
        // The page ran it; the stream goes on, held again.
        rig.clock += 1
        rig.pacer.delivered()
        rig.arrive()
        #expect(rig.calls == 1)
        #expect(rig.pacer.held)
    }

    @Test func aHiddenPaneDrainsABacklogAtTheHiddenInterval() {
        let rig = Rig(hidden: true)
        // A full flush's backlog (the socket says so) leaves more after its call.
        rig.arrive(urgent: true, capped: 1)
        #expect(rig.calls == 1)
        rig.clock += 0.0625
        rig.pacer.delivered()
        #expect(rig.calls == 1, "the rest of a backlog went inside the hidden interval")
        #expect(rig.pacer.waitingWhileHidden)
        rig.clock += 0.25
        rig.deadline.fire()
        #expect(rig.calls == 2)
    }

    /// The page's events, one entry per bridge call, awaited as they arrive.
    final class Calls: @unchecked Sendable { // crash-allow: test support; every access holds the lock
        private let state = Mutex<(calls: [[String]], waiters: [(String, CheckedContinuation<[String], Never>)])>(([], []))

        func deliver(_ frames: [String]) {
            let ready = state.withLock { state -> [(CheckedContinuation<[String], Never>, [String])] in
                state.calls.append(frames)
                var ready: [(CheckedContinuation<[String], Never>, [String])] = []
                state.waiters.removeAll { needle, waiter in
                    guard let call = state.calls.first(where: { $0.contains { $0.contains(needle) } }) else { return false }
                    ready.append((waiter, call))
                    return true
                }
                return ready
            }
            for (waiter, call) in ready { waiter.resume(returning: call) }
        }

        /// The first call with a frame that contains `needle`.
        func call(containing needle: String) async -> [String] {
            await withCheckedContinuation { waiter in
                let found = state.withLock { state -> [String]? in
                    if let call = state.calls.first(where: { $0.contains { $0.contains(needle) } }) { return call }
                    state.waiters.append((needle, waiter))
                    return nil
                }
                if let found { waiter.resume(returning: found) }
            }
        }

        var count: Int { state.withLock { $0.calls.count } }
    }

}
