import CmuxNextDaemon
import CmuxNextSettings
import Foundation
import Observation
import Testing
@testable import CmuxNextAgentPane

/// The composer strip's machine dot (`machineLink`, the sidebar header's same word) and the
/// reconnect a chat's use of a down machine runs (Leo, 2026-10-28: "as if you were working on your
/// own computer, but now it's remote").
@MainActor @Suite(.serialized)
struct AgentPaneMachineLinkTests {
    @Test func thePaneEventCarriesTheWord() {
        let state = AgentPaneMachineLink.State(machine: "m-1", link: "connecting", words: "Reconnecting…")
        #expect(AgentPaneMachineLink.event(state).kind == "machineLink")
        #expect(AgentPaneMachineLink.event(state).value == ["machine": "m-1", "link": "connecting", "words": "Reconnecting…"])
        #expect(AgentPaneMachineLink.event(nil).value == .null, "a chat on this Mac has no machine dot")
    }

    /// The page tells a link that ended from one on its way, says why, and when the app tries again (cmux#74023).
    @Test func theEventCarriesStatusDetailAndRetryTime() {
        let state = AgentPaneMachineLink.State(machine: "vm_1", link: "offline", words: "Failed", status: "failed",
                                               detail: "The machine's connection isn't ready yet (parked_timeout).",
                                               retryAt: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(AgentPaneMachineLink.event(state).value == [
            "machine": "vm_1", "link": "offline", "words": "Failed", "status": "failed",
            "detail": "The machine's connection isn't ready yet (parked_timeout).", "retryAt": .number(1_800_000_000_000),
        ])
        #expect(state.ended)
        #expect(!AgentPaneMachineLink.State(machine: "vm_1", link: "offline", words: "Offline", status: "offline").ended,
                "an offline link the app still redials is not one it ended")
        #expect(!AgentPaneMachineLink.State(machine: "vm_1", link: "paused", words: "Paused", status: "paused").ended)
    }

    /// cmux#74023: a shown chat's ended Cloud link was never dialed again, so the chat read "Reconnecting…" for hours.
    /// Each ended link gets one retry at a time, on a growing jittered backoff that a link coming up starts over;
    /// a link back or no longer shown cancels its retry.
    @Test func anEndedLinkRetriesOnABackoffUntilItComesUp() {
        #expect(EndedLinkRetry.delay(attempt: 0, jitter: 0.5) == .seconds(5))
        #expect(EndedLinkRetry.delay(attempt: 1, jitter: 0.5) == .seconds(10))
        #expect(EndedLinkRetry.delay(attempt: 9, jitter: 0.5) == .seconds(60), "at most a minute")
        #expect(EndedLinkRetry.delay(attempt: 0, jitter: 0) == .seconds(4))
        #expect(EndedLinkRetry.delay(attempt: 0, jitter: 1) == .seconds(6))

        let ended = AgentPaneMachineLink.State(machine: "vm_1", link: "offline", words: "", status: "disconnected")
        let now = Date(timeIntervalSince1970: 1_000)
        var schedule = EndedLinkRetry.Schedule()
        var plan = schedule.reconcile([ended], now: now, jitter: { 0.5 })
        #expect(plan.scheduled.map { $0.0 } == ["vm_1"] && plan.scheduled.map { $0.1 } == [.seconds(5)])
        #expect(schedule.stamped(ended).retryAt == now.addingTimeInterval(5))
        #expect(schedule.reconcile([ended, ended], now: now, jitter: { 0.5 }).scheduled.isEmpty, "one retry per machine")

        schedule.fired("vm_1")
        plan = schedule.reconcile([ended], now: now, jitter: { 0.5 })
        #expect(plan.scheduled.map { $0.1 } == [.seconds(10)], "the next one waits longer")

        let connecting = AgentPaneMachineLink.State(machine: "vm_1", link: "connected", words: "", status: "connecting")
        plan = schedule.reconcile([connecting], now: now, jitter: { 0.5 })
        #expect(plan.cancelled == ["vm_1"] && plan.scheduled.isEmpty, "a link on its way cancels the retry")
        #expect(schedule.stamped(connecting).retryAt == nil)

        _ = schedule.reconcile([AgentPaneMachineLink.State(machine: "vm_1", link: "connected", words: "", status: "connected")], now: now)
        plan = schedule.reconcile([ended], now: now, jitter: { 0.5 })
        #expect(plan.scheduled.map { $0.1 } == [.seconds(5)], "a link that came up starts the backoff over")
        #expect(schedule.reconcile([], now: now).cancelled == ["vm_1"], "a machine no chat shows is not retried")
    }

    private struct Down: Error {}

    private actor Calls {
        var endpoint = 0
        var reconnect: [String] = []
        func tapEndpoint() -> Int { endpoint += 1; return endpoint }
        func tapReconnect(_ machine: String) { reconnect.append(machine) }
    }

    /// A connection to a down machine (its endpoint, its socket or its handshake failing) reconnects
    /// it once and goes on; a machine that does not come back fails as it did, and a connection
    /// that works never reconnects.
    @Test func aDownMachineReconnectsOnUse() async throws {
        let calls = Calls()
        let socket = DaemonEndpoint(socketPath: "/tmp/acpmux-test.sock")
        let comesBack = try await AgentSessionAttachClient.retrying({ _ in
            if await calls.tapEndpoint() == 1 { throw Down() }
            return socket
        }, reconnect: { await calls.tapReconnect("box"); return true })
        #expect(comesBack == socket)
        #expect(await calls.reconnect == ["box"])

        await #expect(throws: Down.self) {
            try await AgentSessionAttachClient.retrying({ _ throws -> DaemonEndpoint in throw Down() }, reconnect: { false })
        }

        let up = Calls()
        let fine = try await AgentSessionAttachClient.retrying({ _ in socket }, reconnect: { await up.tapReconnect("box"); return true })
        #expect(fine == socket)
        #expect(await up.reconnect.isEmpty)
    }

    @Observable @MainActor final class Machine {
        var use: AgentPaneMachineLink.Use
        init(_ use: AgentPaneMachineLink.Use) { self.use = use }
    }

    /// A down machine runs its header's Reconnect and the wait ends at its handshake; one on its
    /// way is only waited for; one a person must fix is never reconnected; the wait is bounded.
    @Test func theWaitEndsAtTheHandshake() async {
        let link = AgentPaneMachineLink()
        let machine = Machine(.down)
        var ran: [String] = []
        link.use = { _ in machine.use }
        // The handshake finishes after the reconnect returned, while the chat waits.
        link.reconnect = { id in ran.append(id); machine.use = .coming; Task { machine.use = .up } }
        #expect(await link.awaitLink("box"))
        #expect(ran == ["box"])

        machine.use = .stuck
        #expect(await link.awaitLink("box") == false)
        #expect(ran == ["box"], "sign-in or an update waits for a person")

        machine.use = .coming
        link.budget = .milliseconds(20)
        #expect(await link.awaitLink("box") == false, "a link that never comes back fails as it did")
        #expect(ran == ["box"], "a machine on its way is not reconnected again")

        // A reconnect that ends needing a person (a refused sign-in, a required update) fails the
        // send at once, not after the budget.
        link.budget = .seconds(30)
        machine.use = .down
        link.reconnect = { id in ran.append(id); machine.use = .coming; Task { machine.use = .stuck } }
        let refused = ContinuousClock.now
        #expect(await link.awaitLink("box") == false)
        #expect(ContinuousClock.now - refused < .seconds(5))
        #expect(ran == ["box", "box"])
        machine.use = .coming

        // A link that read as on its way and turns out down (a Cloud link that ended while the
        // machine list is read) is reconnected once by the waiting send, not left to the budget.
        link.budget = .seconds(30)
        link.reconnect = { id in ran.append(id); machine.use = .coming; Task { machine.use = .up } }
        let turning = Task { await link.awaitLink("box") }
        for _ in 0..<10 { await Task.yield() }
        machine.use = .down
        #expect(await turning.value)
        #expect(ran == ["box", "box", "box"], "one Reconnect when the wait saw the link go down")
        machine.use = .coming

        // A send cancelled while it waits stops waiting at once, well inside the budget.
        link.budget = .seconds(30)
        let started = ContinuousClock.now
        let send = Task { await link.awaitLink("box") }
        // Let it start waiting (both run on the main actor) before the cancel.
        for _ in 0..<10 { await Task.yield() }
        send.cancel()
        #expect(await send.value == false)
        #expect(ContinuousClock.now - started < .seconds(5))
    }
}
