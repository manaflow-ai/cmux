import Foundation
import os
import Testing
import CmuxNextCompat
@testable import CmuxNextDaemon

/// `agent-session-presence-v1` over a real daemon line socket: a daemon that lists it gets the
/// typing and view verbs and the client's echo in `set-client-info` (so it streams presence); one
/// that does not gets neither verb and no echo, so an older daemon sees nothing new.
@Suite(.timeLimit(.minutes(1))) struct AgentSessionAttachClientPresenceTests {
    private struct EndpointFailure: Error {}

    @Test func aDaemonWithPresenceGetsTypingViewAndTheEcho() async throws {
        let daemon = try PresenceDaemon(capabilities: ["agent-session-attach-v1", "agent-session-presence-v1"])
        defer { daemon.stop() }
        let client = AgentSessionAttachClient(surface: 7) { DaemonEndpoint(socketPath: daemon.path) }
        try await client.typing(true)
        try await client.view(false)
        await client.close()
        let sent = daemon.frames
        #expect(sent.map { $0["cmd"] as? String } == ["identify", "set-client-info", "agent-session-typing", "agent-session-view"])
        #expect(sent[1]["capabilities"] as? [String] == ["agent-session-presence-v1"])
        #expect(sent[2]["on"] as? Bool == true && sent[2]["surface"] as? Int == 7)
        #expect(sent[3]["visible"] as? Bool == false)
    }

    @Test func aDaemonWithAttentionGetsTheReadCutoverFields() async throws {
        let daemon = try PresenceDaemon(capabilities: [
            "agent-session-attach-v1", "agent-session-presence-v1", "agent-session-attention-v1",
        ])
        defer { daemon.stop() }
        let client = AgentSessionAttachClient(surface: 7) { DaemonEndpoint(socketPath: daemon.path) }
        try await client.view(true, attending: false, seenSeq: 41)
        await client.close()
        let sent = daemon.frames
        #expect(sent.map { $0["cmd"] as? String } == ["identify", "set-client-info", "agent-session-view"])
        #expect(sent[2]["visible"] as? Bool == true)
        #expect(sent[2]["attending"] as? Bool == false)
        #expect(sent[2]["seen_seq"] as? Int == 41)
    }

    /// acpmux's answer to the view (`{lastReturn?, readThrough?}`) comes back to the caller: the
    /// person may have read the chat on another device, and the page draws no line over what they
    /// read (`_acpmux/view` `readThrough`, cmux#75990). It was dropped here before.
    @Test func theViewAnswerComesBackToTheCaller() async throws {
        let daemon = try PresenceDaemon(
            capabilities: ["agent-session-attach-v1", "agent-session-presence-v1", "agent-session-attention-v1"],
            answers: ["agent-session-view": ["readThrough": 40, "lastReturn": ["since": 12, "turns": 2] as [String: any Sendable]]]
        )
        defer { daemon.stop() }
        let client = AgentSessionAttachClient(surface: 7) { DaemonEndpoint(socketPath: daemon.path) }
        let answer = try await client.view(true, attending: true, seenSeq: nil)
        await client.close()
        let object = try JSONSerialization.jsonObject(with: answer) as? [String: Any]
        #expect(object?["readThrough"] as? Int == 40)
        #expect((object?["lastReturn"] as? [String: Any])?["since"] as? Int == 12)
    }

    @Test func anOlderDaemonGetsNoNewVerbAndNoEcho() async throws {
        let daemon = try PresenceDaemon(capabilities: ["agent-session-attach-v1"])
        defer { daemon.stop() }
        let client = AgentSessionAttachClient(surface: 7) { DaemonEndpoint(socketPath: daemon.path) }
        try await client.typing(true)
        try await client.view(true)
        await client.close()
        let sent = daemon.frames
        #expect(sent.map { $0["cmd"] as? String } == ["identify", "set-client-info"])
        #expect((sent[1]["capabilities"] as? [String] ?? []).isEmpty)
    }

    /// A first connection whose handshake fails (its daemon does not serve attach) ends no
    /// attachment when the machine link reconnects: the retry attaches, and the page's handler
    /// gets no `agent-session-closed` from the failed try.
    @Test func aFailedHandshakeThatReconnectsEndsNoAttachment() async throws {
        let refusing = try PresenceDaemon(capabilities: [])
        defer { refusing.stop() }
        let serving = try PresenceDaemon(capabilities: ["agent-session-attach-v1"])
        defer { serving.stop() }
        let tries = OSAllocatedUnfairLock(initialState: 0)
        let reconnects = OSAllocatedUnfairLock(initialState: 0)
        let events = OSAllocatedUnfairLock<[String]>(initialState: [])
        let client = AgentSessionAttachClient(surface: 7, reconnect: { reconnects.withLock { $0 += 1 }; return true }) {
            DaemonEndpoint(socketPath: tries.withLock { count in count += 1; return count } == 1 ? refusing.path : serving.path)
        }
        _ = try await client.attach(afterSeq: nil, beforeSeq: nil, limit: nil, kinds: nil) { name, _ in
            events.withLock { $0.append(name) }
        }
        // Let the failed try's close run before checking.
        try await Task.sleep(for: .milliseconds(200))
        #expect(reconnects.withLock { $0 } == 1)
        #expect(!events.withLock { $0 }.contains("agent-session-closed"))
        #expect(serving.frames.map { $0["cmd"] as? String }.contains("agent-session-attach"))
        await client.close()
    }

    /// Without a reconnect, or when the link does not come back, a failed handshake ends the
    /// attachment as before.
    @Test func aFailedHandshakeThatDoesNotReconnectEndsTheAttachment() async throws {
        let refusing = try PresenceDaemon(capabilities: [])
        defer { refusing.stop() }
        let events = OSAllocatedUnfairLock<[String]>(initialState: [])
        let client = AgentSessionAttachClient(surface: 7, reconnect: { false }) { DaemonEndpoint(socketPath: refusing.path) }
        await #expect(throws: AgentSessionAttachError.self) {
            _ = try await client.attach(afterSeq: nil, beforeSeq: nil, limit: nil, kinds: nil) { name, _ in
                events.withLock { $0.append(name) }
            }
        }
        #expect(events.withLock { $0 } == ["agent-session-closed"])
        await client.close()
    }

    @Test func anEndpointFailureThatDoesNotReconnectClosesTheAttachment() async throws {
        let events = OSAllocatedUnfairLock<[String]>(initialState: [])
        let client = AgentSessionAttachClient(surface: 7, reconnect: { false }) {
            throw EndpointFailure()
        }
        await #expect(throws: EndpointFailure.self) {
            _ = try await client.attach(afterSeq: nil, beforeSeq: nil, limit: nil, kinds: nil) { name, _ in
                events.withLock { $0.append(name) }
            }
        }
        #expect(events.withLock { $0 } == ["agent-session-closed"])
        await client.close()
    }

    /// The bundled daemon serves it, and only the attach client echoes it: every other connection's
    /// `set-client-info` leaves it out, so presence never streams to a connection that draws none.
    @Test func onlyTheAttachClientEchoesPresence() {
        let name = DaemonCapability.agentSessionPresence.rawValue
        #expect(DaemonCapability.isServedByBundledDaemon(name))
        #expect(DaemonCapability.optional.contains(name))
        #expect(!DaemonCapability.advertised.contains(name))
        #expect(!DaemonCapability.handshakeCapabilities(DaemonCapability.advertised, resolvesShellIntegration: true,
                                                        echoesPlacementShift: true).contains(name))
    }
}

/// A unix socket that answers `identify` with `capabilities`, a command in `answers` with its
/// data, and every other command `ok`, and records each request.
nonisolated final class PresenceDaemon: @unchecked Sendable {  // the fd is written once in init and closed once in stop
    let path: String
    private let descriptor: Int32
    private let recorded = Mutex<[Data]>([])
    private let clients = Mutex<[Int32]>([])
    var frames: [[String: Any]] {
        recorded.withLock { $0 }.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    func waitForFrame(_ command: String, timeout: Duration = .seconds(5)) async -> [String: Any]? {
        let deadline = ContinuousClock.now + timeout
        while true {
            if let frame = frames.first(where: { $0["cmd"] as? String == command }) { return frame }
            guard ContinuousClock.now < deadline else { return nil }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private let answers: [String: [String: any Sendable]]
    /// Answers a request itself: the reply without its id. nil leaves it to the rest.
    private let reply: @Sendable ([String: Any]) -> [String: Any]?

    init(capabilities: [String], answers: [String: [String: any Sendable]] = [:], reply: @escaping @Sendable ([String: Any]) -> [String: Any]? = { _ in nil }) throws {
        self.answers = answers
        self.reply = reply
        path = FileManager.default.temporaryDirectory
            .appendingPathComponent("asp-\(UUID().uuidString.prefix(8)).sock").path
        descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = path
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8)
            buffer[path.utf8.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(descriptor, 4) == 0 else { throw POSIXError(.EADDRINUSE) }
        let identity: [String: Any] = ["app": "cmux-tui", "protocol": 12, "generation": "boot-1", "capabilities": capabilities]
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(descriptor, nil, nil)
                guard client >= 0 else { return }
                self.clients.withLock { $0.append(client) }
                Thread.detachNewThread { self.serve(client, identity: identity) }
            }
        }
    }

    private func serve(_ client: Int32, identity: [String: Any]) {
        defer { close(client) }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = recv(client, &chunk, chunk.count, 0)
            guard count > 0 else { return }
            buffer += Data(chunk[0..<count])
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = object["id"] else { continue }
                recorded.withLock { $0.append(line) }
                let cmd = object["cmd"] as? String ?? ""
                let data: [String: Any] = cmd == "identify" ? identity : answers[cmd] ?? [:]
                var answer = self.reply(object) ?? ["ok": true, "data": data]
                answer["id"] = id
                guard var reply = try? JSONSerialization.data(withJSONObject: answer) else { continue }
                reply.append(0x0A)
                _ = reply.withUnsafeBytes { send(client, $0.baseAddress, reply.count, 0) }
            }
        }
    }

    /// Ends every connection accepted so far (each one's thread then closes it).
    func dropClients() {
        for client in clients.withLock({ $0 }) { shutdown(client, SHUT_RDWR) }
    }

    func stop() {
        shutdown(descriptor, SHUT_RDWR)
        close(descriptor)
        unlink(path)
    }
}
