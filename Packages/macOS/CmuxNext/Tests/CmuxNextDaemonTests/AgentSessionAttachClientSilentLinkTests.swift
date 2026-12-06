import Foundation
import os
import Testing
@testable import CmuxNextDaemon

/// A Cloud chat took no follow-up (cmux#74712): its machine's link went away while the local
/// socket to it stayed open (a carrier that keeps the socket of a paused or dropped machine), so
/// every prompt went out on that dead connection and timed out, the next one on the same
/// connection again, until the OS gave up on the socket. A call that times out on a connection
/// that does not answer `identify` either now closes it: the attachment hears `connection_lost`
/// (the page reconnects, which wakes the machine) and the next prompt dials again.
@Suite(.timeLimit(.minutes(1))) struct AgentSessionAttachClientSilentLinkTests {
    @Test func aPromptOnASilentConnectionClosesItAndTheNextPromptDialsAgain() async throws {
        let daemon = try SilentLinkDaemon(silentConnection: 1)
        defer { daemon.stop() }
        let client = AgentSessionAttachClient(surface: 7, requestTimeout: .milliseconds(300)) { DaemonEndpoint(socketPath: daemon.path) }
        let closed = OSAllocatedUnfairLock<[String]>(initialState: [])
        _ = try await client.attach(afterSeq: nil, beforeSeq: nil, limit: nil, kinds: nil) { event, line in
            guard event == "agent-session-closed" else { return }
            let reason = ((try? JSONSerialization.jsonObject(with: line)) as? [String: Any])?["reason"] as? String ?? ""
            closed.withLock { $0.append(reason) }
        }
        daemon.goSilent()
        await #expect(throws: DaemonError.self) { _ = try await client.prompt(id: "follow-up", text: "whats in this folder?") }
        // The close reaches the attachment from the transport's reader, just after the prompt failed.
        for _ in 0..<100 where closed.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(closed.withLock { $0 } == ["connection_lost"])
        _ = try await client.prompt(id: "follow-up", text: "whats in this folder?")
        await client.close()
        #expect(daemon.connections == 2)
        #expect(daemon.prompts(onConnection: 2) == ["follow-up"])
    }

    /// A daemon that is slow but alive still answers `identify` before its queue: its connection,
    /// and the attachment on it, stay.
    @Test func aTimedOutCallOnALiveConnectionKeepsIt() async throws {
        let daemon = try SilentLinkDaemon(silentConnection: nil, holdPrompts: true)
        defer { daemon.stop() }
        let client = AgentSessionAttachClient(surface: 7, requestTimeout: .milliseconds(300)) { DaemonEndpoint(socketPath: daemon.path) }
        let closed = OSAllocatedUnfairLock(initialState: 0)
        _ = try await client.attach(afterSeq: nil, beforeSeq: nil, limit: nil, kinds: nil) { event, _ in
            if event == "agent-session-closed" { closed.withLock { $0 += 1 } }
        }
        await #expect(throws: DaemonError.self) { _ = try await client.prompt(id: "slow", text: "hi") }
        _ = try await client.cancel()
        await client.close()
        #expect(closed.withLock { $0 } == 0)
        #expect(daemon.connections == 1)
    }
}

/// A unix socket daemon: answers `identify`, `set-client-info`, `agent-session-attach` and
/// `agent-session-prompt` at once, except that once ``goSilent()`` is called connection number
/// `silentConnection` reads and answers nothing more while its socket stays open, and with
/// `holdPrompts` a prompt is never answered (identify still is).
private nonisolated final class SilentLinkDaemon: @unchecked Sendable {  // the fd is written once in init and closed once in stop
    let path: String
    private let descriptor: Int32
    private let silentConnection: Int?
    private let holdPrompts: Bool
    private let state = OSAllocatedUnfairLock<(connections: Int, silent: Bool, prompts: [Int: [String]], clients: [Int32])>(
        initialState: (0, false, [:], []))
    var connections: Int { state.withLock { $0.connections } }
    func prompts(onConnection number: Int) -> [String] { state.withLock { $0.prompts[number] ?? [] } }
    func goSilent() { state.withLock { $0.silent = true } }

    init(silentConnection: Int?, holdPrompts: Bool = false) throws {
        self.silentConnection = silentConnection
        self.holdPrompts = holdPrompts
        path = FileManager.default.temporaryDirectory
            .appendingPathComponent("asl-\(UUID().uuidString.prefix(8)).sock").path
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
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(descriptor, nil, nil)
                guard client >= 0 else { return }
                let number = state.withLock { state in
                    state.connections += 1
                    state.clients.append(client)
                    return state.connections
                }
                Thread.detachNewThread { self.serve(client, number: number) }
            }
        }
    }

    private func serve(_ client: Int32, number: Int) {
        let reply = { (object: [String: Any]) in
            guard var line = try? JSONSerialization.data(withJSONObject: object) else { return }
            line.append(0x0A)
            _ = line.withUnsafeBytes { send(client, $0.baseAddress, line.count, 0) }
        }
        let identity: [String: Any] = ["app": "cmux-tui", "protocol": 12, "generation": "boot-1",
                                       "capabilities": ["agent-session-attach-v1"]]
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = recv(client, &chunk, chunk.count, 0)
            guard count > 0 else { return }
            // The link under the socket is gone: nothing more is read or answered, the socket stays open.
            if number == silentConnection, state.withLock({ $0.silent }) { continue }
            buffer += Data(chunk[0..<count])
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = object["id"] else { continue }
                switch object["cmd"] as? String {
                case "identify":
                    reply(["id": id, "ok": true, "data": identity])
                case "agent-session-attach":
                    reply(["id": id, "ok": true, "data": ["session": ["sessionId": "s1"], "events": [Any]()]])
                case "agent-session-prompt":
                    let prompt = object["prompt_id"] as? String ?? ""
                    state.withLock { $0.prompts[number, default: []].append(prompt) }
                    if !holdPrompts { reply(["id": id, "ok": true, "data": ["turn_id": "t1"]]) }
                default:
                    reply(["id": id, "ok": true, "data": [:]])
                }
            }
        }
    }

    func stop() {
        shutdown(descriptor, SHUT_RDWR)
        close(descriptor)
        unlink(path)
        for client in state.withLock({ $0.clients }) { shutdown(client, SHUT_RDWR); close(client) }
    }
}
