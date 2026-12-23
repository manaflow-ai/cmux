import CmuxMobileAgentChat
import Foundation
import Testing
@testable import CmuxMobileLive

#if os(iOS)
/// Bench only, not for merge: the two kept-chat tests of `CloudMachineConnectionTests`, each run 50
/// times as written (the send checked at once, after the local echo) and 50 times with the send
/// waited for. One recorded issue per test carries the counts (`LOOPCOUNT`).
@MainActor @Suite(.serialized, .timeLimit(.minutes(20))) struct CloudMachineConnectionLoopTests {
    typealias Base = CloudMachineConnectionTests

    func until(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
        await ObservationWait(condition, budget: CloudChatsLiveTests.waitLimit).value
    }

    /// The wire is not observed: polled, 10 s at most.
    func sentLands(_ wire: CloudChatsLiveTests.Wire, _ prompt: String) async -> Bool {
        for _ in 0 ..< 1000 {
            if wire.sent.contains(where: { $0.0 == "vm" && $0.1 == "shared" && $0.2 == prompt }) { return true }
            try? await Task.sleep(for: .milliseconds(10)) // test: polls the fake wire
        }
        return false
    }

    /// nil when it passed, else the first check that failed.
    func delayedConnect(wait: Bool) async -> String? {
        let mac = Base.DelayedConnect(Base.machine)
        let connection = CloudMachineConnection()
        guard let session = AcpmuxSession(.object(["sessionId": .string("shared"), "name": .string("vm"), "harness": .string("fake")])) else { return "kept" }
        let kept = [session]
        defer { mac.relay.disconnect() }
        let listTask = Task {
            let generation = CloudChatsMemory.shared.generation
            connection.open(attempt: 0, connect: mac.connect)
            return generation
        }
        let openingGeneration = await listTask.value
        for _ in 0..<1000 where mac.gate == nil { await Task.yield() }
        guard let gate = mac.gate else { return "gate" }
        guard case .waiting = connection.destination(for: "shared", kept: kept) else { return "waiting" }
        listTask.cancel()
        connection.open(attempt: 0, connect: mac.connect)
        guard mac.calls == 1 else { return "calls" }
        gate.resume()
        guard await until({ connection.relay?.hub.isReady == true }) else { return "ready" }
        guard case .chat(let store) = connection.destination(for: "shared", kept: kept) else { return "chat" }
        store.send(prompt: "hello after the wait")
        guard await until({ !store.turns.isEmpty }) else { return "turns" }
        let sent = wait ? await sentLands(mac.wire, "hello after the wait")
            : mac.wire.sent.contains { $0.0 == "vm" && $0.1 == "shared" && $0.2 == "hello after the wait" }
        guard sent else { return "sent" }
        guard connection.relayGeneration == openingGeneration else { return "generation" }
        return nil
    }

    func failedThenReconnect(wait: Bool) async -> String? {
        let connection = CloudMachineConnection()
        guard let session = AcpmuxSession(.object(["sessionId": .string("shared"), "name": .string("vm"), "harness": .string("fake")])) else { return "kept" }
        let kept = [session]
        struct Offline: Error {}
        let failing = Task { connection.open(attempt: 0, connect: { throw Offline() }) }
        failing.cancel()
        guard await until({ connection.error == .unreachable }) else { return "unreachable" }
        guard case .unavailable = connection.destination(for: "shared", kept: kept) else { return "unavailable" }
        let mac = Base.DelayedConnect(Base.machine)
        defer { mac.relay.disconnect() }
        connection.open(attempt: 1, connect: mac.connect)
        guard connection.error == nil else { return "error" }
        for _ in 0..<1000 where mac.gate == nil { await Task.yield() }
        guard case .waiting = connection.destination(for: "shared", kept: kept) else { return "waiting" }
        guard let gate = mac.gate else { return "gate" }
        gate.resume()
        guard await until({ connection.relay?.hub.isReady == true }) else { return "ready" }
        guard case .chat(let store) = connection.destination(for: "shared", kept: kept) else { return "chat" }
        store.send(prompt: "hello after reconnect")
        guard await until({ !store.turns.isEmpty }) else { return "turns" }
        let sent = wait ? await sentLands(mac.wire, "hello after reconnect")
            : mac.wire.sent.contains { $0.0 == "vm" && $0.1 == "shared" && $0.2 == "hello after reconnect" }
        return sent ? nil : "sent"
    }

    func tally(_ name: String, _ run: (Bool) async -> String?) async {
        var line = "LOOPCOUNT \(name)"
        for wait in [false, true] {
            var reasons: [String: Int] = [:]
            for _ in 0 ..< 50 { if let r = await run(wait) { reasons[r, default: 0] += 1 } }
            let failed = reasons.values.reduce(0, +)
            line += " \(wait ? "waiting" : "plain")=\(failed)/50 \(reasons.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" })"
        }
        print(line)
        Issue.record(Comment(rawValue: line))
    }

    @Test func loopDelayedConnect() async { await tally("delayedConnect", delayedConnect(wait:)) }
    @Test func loopFailedThenReconnect() async { await tally("failedThenReconnect", failedThenReconnect(wait:)) }
}
#endif
