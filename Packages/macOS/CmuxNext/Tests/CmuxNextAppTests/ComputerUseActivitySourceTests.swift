@testable import CmuxNextAgentActivity
import Foundation
import Observation
import Testing

@MainActor
struct ComputerUseActivitySourceTests {
    @Test func sourceFollowsTheHelpersSocketAndFreshTokens() async throws {
        let settings = HelperConnection()
        var sent: [AgentActivitySocketSource.Configuration] = []
        let source = AgentActivitySocketSource(configuration: { settings.value }, send: { configuration, method, args in
            #expect(method == "activity_session_pause")
            #expect(args["id"] as? String == "s")
            sent.append(configuration)
            return [:]
        })
        var changed: CheckedContinuation<Void, Never>?
        source.start { _ in changed?.resume(); changed = nil }
        defer { source.stop() }
        await #expect(throws: AgentActivitySourceError.closed) { try await source.perform(.pause(session: "s")) }
        #expect(sent.isEmpty)
        let first = AgentActivitySocketSource.Configuration(socketPath: "/missing/first/cua.sock", authToken: "agent1",
                                                            hostAuthToken: "host1", machineName: "Test Mac")
        await withCheckedContinuation { continuation in
            changed = continuation
            settings.value = first
        }
        try await source.perform(.pause(session: "s"))
        #expect(sent == [first])
        let restarted = AgentActivitySocketSource.Configuration(socketPath: first.socketPath, authToken: "agent2",
                                                                hostAuthToken: "host2", machineName: "Test Mac")
        await withCheckedContinuation { continuation in
            changed = continuation
            settings.value = restarted
        }
        try await source.perform(.pause(session: "s"))
        #expect(sent == [first, restarted])
        await withCheckedContinuation { continuation in
            changed = continuation
            settings.value = nil
        }
        await #expect(throws: AgentActivitySourceError.closed) { try await source.perform(.pause(session: "s")) }
        #expect(sent == [first, restarted])
    }

    @Test(arguments: [AgentActivityUserOp.export(session: "s"), .openAgent(session: "s"), .openTarget(session: "s"),
                      .stopAll(machine: "local"), .watch(session: "s", on: true)])
    func unsupportedOperationsReportAnError(_ op: AgentActivityUserOp) async {
        let source = AgentActivitySocketSource(configuration: .init(socketPath: "/missing/cua.sock", machineName: "Test Mac"))
        await #expect(throws: AgentActivitySourceError.unsupported(op)) { try await source.perform(op) }
        let requests = AgentActivityRequests(model: AgentActivityModel(source: source), source: source)
        let reply = await requests.reply(to: "perform", params: parameters(op))
        #expect(reply["ok"] as? Bool == false)
        #expect((reply["error"] as? [String: String])?["userMessage"]?.isEmpty == false)
        #expect(requests.model.lastOperationError != nil)
        #expect(requests.model.watching.isEmpty)
    }

    /// A subscription that answers and drops (or overflows) at once, again and again, backs off: an
    /// ok reply only shows the connect worked, so it does not reset the backoff (every reply did, and
    /// the source redialed at the initial step forever). A subscription that held for
    /// ``AgentActivitySocketSource/heldSubscriptionDuration`` before its drop starts from the initial step again.
    @Test func quickDropsAfterAReplyBackOff() throws {
        let source = AgentActivitySocketSource(configuration: .init(socketPath: "/missing/cua.sock", machineName: "Test Mac"))
        let result: [String: Any] = ["type": "sessions", "sessions": [[String: Any]]()]
        let reply = try JSONSerialization.data(withJSONObject: ["ok": true, "result": result] as [String: Any])
        var now = ContinuousClock.now
        var steps: [Int] = []
        // What `lost` does: the backoff after the drop, one wait on it, kept for the next drop.
        func drop(at time: ContinuousClock.Instant) {
            var spacing = source.backoffAfterDrop(now: time)
            steps.append(spacing.attempt)
            _ = spacing.next()
            source.backoff = spacing
        }
        for _ in 0 ..< 4 {
            source.handle(reply, now: now)
            source.handle(reply, now: now)
            now += .milliseconds(200)
            drop(at: now)
        }
        #expect(steps == [0, 1, 2, 3], "each quick drop waits a step longer")
        // A subscription that held: its drop's reconnect starts from the initial step again.
        source.handle(reply, now: now)
        now += AgentActivitySocketSource.heldSubscriptionDuration
        drop(at: now)
        #expect(steps.last == 0)
    }

    private func parameters(_ op: AgentActivityUserOp) -> [String: Any] {
        switch op {
        case .export: ["op": "export", "session": "s"]
        case .openAgent: ["op": "openAgent", "session": "s"]
        case .openTarget: ["op": "openTarget", "session": "s"]
        case .stopAll: ["op": "stopAll", "machine": "local"]
        default: ["op": "watch", "session": "s", "on": true]
        }
    }
}

@MainActor @Observable
private final class HelperConnection {
    var value: AgentActivitySocketSource.Configuration?
}
