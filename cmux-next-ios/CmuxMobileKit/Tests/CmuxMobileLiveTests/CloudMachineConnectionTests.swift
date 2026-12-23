import CmuxMobileAgentChat
import Foundation
import Testing
@testable import CmuxMobileLive

#if os(iOS)
/// Review F1 on cmux#43360: a kept chat tapped while the machine's channel opened pushed a spinner,
/// SwiftUI cancelled the list's `.task`, and the connect there never assigned its relay, so the
/// screen could stay a spinner after the Mac answered. The connect now belongs to
/// ``CloudMachineConnection``; these run the production relay over the Cloud service's fake wire.
@MainActor @Suite(.timeLimit(.minutes(3))) struct CloudMachineConnectionTests {
    /// A Mac that answers the connect only when the test lets it.
    @MainActor final class DelayedConnect {
        var gate: CheckedContinuation<Void, Never>?
        var calls = 0
        let relay: CloudChatRelay
        let wire = CloudChatsLiveTests.Wire()
        init(_ machine: CloudChatMachine) { relay = CloudChatRelay(machine: machine, macID: "mac1") }
        func connect() async throws -> CloudChatRelay {
            calls += 1
            await withCheckedContinuation { gate = $0 }
            relay.bind(wire)
            return relay
        }
    }

    static let machine = CloudChatMachine(machineID: "vm", teamID: "team", name: "vm")

    func until(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
        await ObservationWait(condition, budget: CloudChatsLiveTests.waitLimit).value
    }

    /// Whether the prompt reaches the fake wire within 10 s. The wire is not observed, so it is
    /// polled (`until` waits on observation and would not wake for it).
    func sentLands(_ wire: CloudChatsLiveTests.Wire, _ prompt: String) async -> Bool {
        for _ in 0 ..< 1000 {
            if wire.sent.contains(where: { $0.0 == "vm" && $0.1 == "shared" && $0.2 == prompt }) { return true }
            try? await Task.sleep(for: .milliseconds(10)) // test: polls the fake wire
        }
        return false
    }

    /// The tap is made before the delayed connect succeeds; the list's `.task` is then cancelled (as
    /// SwiftUI does when the chat is pushed over it). The connect still lands, and the tapped kept
    /// chat goes from waiting to a working chat that reaches the machine.
    @Test func aKeptChatTappedBeforeADelayedConnectOpensOnceItSucceeds() async throws {
        let mac = DelayedConnect(Self.machine)
        let connection = CloudMachineConnection()
        let kept = [try #require(AcpmuxSession(.object(["sessionId": .string("shared"), "name": .string("vm"),
                                                        "harness": .string("fake")])))]
        // The list's `.task`: it starts the connect, then is cancelled by the push.
        let listTask = Task {
            let generation = CloudChatsMemory.shared.generation
            connection.open(attempt: 0, connect: mac.connect)
            return generation
        }
        let openingGeneration = await listTask.value
        for _ in 0..<1000 where mac.gate == nil { await Task.yield() }
        let gate = try #require(mac.gate)
        // Tapped now: the pushed screen waits for the channel.
        guard case .waiting = connection.destination(for: "shared", kept: kept) else {
            Issue.record("a kept chat tapped while connecting waits for the channel"); return
        }
        listTask.cancel()
        // The list shown again (the chat popped) or re-evaluated: no second connect.
        connection.open(attempt: 0, connect: mac.connect)
        #expect(mac.calls == 1)

        gate.resume()
        #expect(await until { connection.relay?.hub.isReady == true })
        guard case .chat(let store) = connection.destination(for: "shared", kept: kept) else {
            Issue.record("the tapped chat opens once the channel is ready"); return
        }
        store.send(prompt: "hello after the wait")
        #expect(await until { !store.turns.isEmpty })
        // The turn shows at once (the local echo); the send reaches the wire after it.
        #expect(await sentLands(mac.wire, "hello after the wait"), "the prompt never reached the machine")
        #expect(connection.relayGeneration == openingGeneration)
        mac.relay.disconnect()
    }

    /// A kept chat tapped while the first connect fails, then Reconnect: the pushed chat says it is
    /// unavailable while nothing is connecting, waits again while the new attempt connects, and opens
    /// as a working chat once the Mac answers.
    @Test func aKeptChatTappedThroughAFailedConnectAndReconnectOpens() async throws {
        let connection = CloudMachineConnection()
        let kept = [try #require(AcpmuxSession(.object(["sessionId": .string("shared"), "name": .string("vm"),
                                                        "harness": .string("fake")])))]
        struct Offline: Error {}
        let failing = Task { connection.open(attempt: 0, connect: { throw Offline() }) }
        failing.cancel()  // the push cancels the list's `.task`
        #expect(await until { connection.error == .unreachable })
        guard case .unavailable = connection.destination(for: "shared", kept: kept) else {
            Issue.record("a failed connect does not leave the tapped chat waiting"); return
        }

        let mac = DelayedConnect(Self.machine)
        connection.open(attempt: 1, connect: mac.connect)  // Reconnect
        #expect(connection.error == nil)
        for _ in 0..<1000 where mac.gate == nil { await Task.yield() }
        guard case .waiting = connection.destination(for: "shared", kept: kept) else {
            Issue.record("the tapped chat waits while Reconnect connects"); return
        }
        try #require(mac.gate).resume()
        #expect(await until { connection.relay?.hub.isReady == true })
        guard case .chat(let store) = connection.destination(for: "shared", kept: kept) else {
            Issue.record("the tapped chat opens after Reconnect"); return
        }
        store.send(prompt: "hello after reconnect")
        #expect(await until { !store.turns.isEmpty })
        // The turn shows at once (the local echo); the send reaches the wire after it.
        #expect(await sentLands(mac.wire, "hello after reconnect"), "the prompt never reached the machine")
        mac.relay.disconnect()
    }

    /// Reconnect is a new attempt: it connects again, and the earlier attempt's late answer is dropped.
    @Test func reconnectStartsANewAttemptAndDropsTheOldAnswer() async throws {
        let old = DelayedConnect(Self.machine)
        let new = DelayedConnect(Self.machine)
        let connection = CloudMachineConnection()
        connection.open(attempt: 0, connect: old.connect)
        for _ in 0..<1000 where old.gate == nil { await Task.yield() }
        connection.open(attempt: 1, connect: new.connect)
        for _ in 0..<1000 where new.gate == nil { await Task.yield() }
        try #require(new.gate).resume()
        #expect(await until { connection.relay === new.relay })
        try #require(old.gate).resume()
        for _ in 0..<100 { await Task.yield() }
        #expect(connection.relay === new.relay)
        old.relay.disconnect()
        new.relay.disconnect()
    }

    @Test func noMacToConnectThroughSaysSo() {
        let connection = CloudMachineConnection()
        connection.open(attempt: 0, connect: nil)
        #expect(connection.error == .noMac)
        guard case .unavailable = connection.destination(for: "shared", kept: nil) else {
            Issue.record("no chat opens without a Mac"); return
        }
    }
}
#endif
