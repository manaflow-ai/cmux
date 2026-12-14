import Foundation
import CmuxNextCompat
import Testing
@testable import CmuxNextAgentPane

/// Fork from here on a Cloud chat ("fork and side chats should just work in cloud chats as well"):
/// the page's `acp.session.fork` through a finished turn, or of a working chat as it is now, goes to
/// this chat's daemon (`agent-session-fork-v1`, `agent-session-fork-live-v1`), the fork is noted as this chat's child so the host opens it in its own
/// tab, the handshake lists the operation only where the daemon serves it, and an observer never forks.
@Suite(.timeLimit(.minutes(1))) struct RemoteAcpmuxForkTests {
    nonisolated final class FakeClient: AgentSessionRemoteClient {
        let calls = Mutex<[String]>([])
        let isReadOnly: Bool
        let served: Bool

        init(readOnly: Bool = false, served: Bool = true) {
            isReadOnly = readOnly
            self.served = served
        }

        func attach(_ page: AgentSessionPage, events handler: @escaping @Sendable (AgentSessionRemoteEvent) -> Void) async throws -> Data {
            Data(#"{"session":{"sessionId":"acp_1"},"events":[],"hasMore":false,"lastSeq":3}"#.utf8)
        }

        func events(_ page: AgentSessionPage) async throws -> Data { Data(#"{"events":[],"hasMore":false,"lastSeq":3}"#.utf8) }
        func prompt(id: String, text: String) async throws -> Data { Data(#"{}"#.utf8) }
        func cancel() async throws {}
        func permission(id: String, option: String, answers: Data?, annotations: Data?, decisionNonce: String?,
                        personDecision: String?) async throws {}
        func detach() async {}
        func close() async {}
        func setModel(_ modelId: String) async throws -> Data { Data("{}".utf8) }
        func setMode(_ modeId: String) async throws -> Data { Data("{}".utf8) }
        func setConfig(id configId: String, value: String) async throws -> Data { Data("{}".utf8) }

        func servesFork() async -> Bool { served }

        func fork(throughSeq: Int?) async throws -> Data {
            let count = calls.withLock { $0.append(throughSeq.map(String.init) ?? "live"); return $0.count }
            return try JSONSerialization.data(withJSONObject: ["sessionId": "acp_fork_\(count)"])
        }
    }

    typealias Frames = RemoteAcpmuxObserverTests.Frames

    static func wire(_ client: FakeClient, host: String) async throws -> (RemoteAcpmuxWire, Frames) {
        let frames = Frames()
        let wire = RemoteAcpmuxWire(client: client, session: "sub", host: host)
        try await wire.open(onFrame: { frames.append($0) }, onClose: { _, _ in })
        return (wire, frames)
    }

    static func error(_ frames: Frames, _ id: Int) -> [String: Any]? {
        (frames.reply(id)?["error"] as? [String: Any])?["data"] as? [String: Any]
    }

    static func operations(_ frames: Frames, _ id: Int) -> [String] {
        let acpmux = ((frames.reply(id)?["result"] as? [String: Any])?["_meta"] as? [String: Any])?["acpmux"] as? [String: Any]
        return acpmux?["operations"] as? [String] ?? []
    }

    @Test func theHandshakeListsForkOnlyWhereTheDaemonServesIt() async throws {
        for served in [true, false] {
            let (wire, frames) = try await Self.wire(FakeClient(served: served), host: "fork-handshake")
            wire.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1}}"#) { _ in }
            try await Self.waitUntil { frames.reply(1) != nil }
            #expect(Self.operations(frames, 1).contains(RemoteAcpmuxWire.forkMethod) == served)
        }
    }

    @Test func aNewChatListsForkFromItsMachinesDaemon() async throws {
        let start: RemoteAcpmuxWire.Start = { _, _, _ in throw CancellationError() }
        for served in [true, false] {
            let frames = Frames()
            let wire = RemoteAcpmuxWire(start: start, servesFork: served)
            try await wire.open(onFrame: { frames.append($0) }, onClose: { _, _ in })
            wire.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1}}"#) { _ in }
            try await Self.waitUntil { frames.reply(1) != nil }
            #expect(Self.operations(frames, 1).contains(RemoteAcpmuxWire.forkMethod) == served)
        }
    }

    @Test func aForkStaysOnThisChatsMachineAsItsChild() async throws {
        let client = FakeClient()
        let host = "fork-\(UUID().uuidString)"
        let (wire, frames) = try await Self.wire(client, host: host)
        // The page attaches before it can fork: the attach names acpmux's id of the chat ("acp_1"),
        // which the tab records under another name ("sub").
        wire.send(#"{"jsonrpc":"2.0","id":1,"method":"_acpmux/attach","params":{"sessionId":"sub"}}"#) { _ in }
        try await Self.waitUntil { frames.reply(1) != nil }
        // The page's own extras (its request id and cancel token) ride along and change nothing.
        wire.send(#"{"jsonrpc":"2.0","id":2,"method":"acp.session.fork","params":{"sessionId":"sub","throughSeq":4,"requestId":"r1","cancelToken":"c1"}}"#) { _ in }
        try await Self.waitUntil { frames.reply(2) != nil }
        // Fork Conversation of a working chat: the chat as it is now.
        wire.send(#"{"jsonrpc":"2.0","id":3,"method":"acp.session.fork","params":{"sessionId":"sub","live":true}}"#) { _ in }
        try await Self.waitUntil { frames.reply(3) != nil }
        #expect((frames.reply(2)?["result"] as? [String: Any])?["sessionId"] as? String == "acp_fork_1")
        #expect((frames.reply(3)?["result"] as? [String: Any])?["sessionId"] as? String == "acp_fork_2")
        #expect(client.calls.withLock { $0 } == ["4", "live"])
        let parents = await MainActor.run {
            ["acp_fork_1", "acp_fork_2"].map { RemoteAgentSessionLinks.shared.parent(of: $0, host: host) }
        }
        #expect(parents == ["acp_1", "acp_1"])
    }

    @Test func anotherChatOrAnUnservedForkMakesNothing() async throws {
        let client = FakeClient()
        let (wire, frames) = try await Self.wire(client, host: "fork-refused")
        for frame in [
            #"{"jsonrpc":"2.0","id":2,"method":"acp.session.fork","params":{"sessionId":"acp_other","throughSeq":4}}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"acp.session.fork","params":{"sessionId":"sub"}}"#,
            #"{"jsonrpc":"2.0","id":4,"method":"acp.session.fork","params":{"sessionId":"sub","throughSeq":0}}"#,
            #"{"jsonrpc":"2.0","id":5,"method":"acp.session.fork","params":{"sessionId":"sub","throughSeq":6.5}}"#,
            #"{"jsonrpc":"2.0","id":6,"method":"acp.session.fork","params":{"sessionId":"sub","throughSeq":4,"live":true}}"#,
            #"{"jsonrpc":"2.0","id":7,"method":"acp.session.fork","params":{"sessionId":"sub","throughSeq":true}}"#,
            #"{"jsonrpc":"2.0","id":8,"method":"acp.session.fork","params":{"sessionId":"sub","throughSeq":4,"harness":"codex"}}"#,
            #"{"jsonrpc":"2.0","id":9,"method":"acp.session.fork","params":{"sessionId":"sub","throughSeq":4,"subagentId":"a1"}}"#,
            #"{"jsonrpc":"2.0","id":10,"method":"acp.session.fork","params":{"sessionId":"sub","beforePromptId":"p1"}}"#,
            #"{"jsonrpc":"2.0","id":11,"method":"acp.session.fork","params":{"sessionId":"sub","live":true,"prompt":"hi"}}"#,
        ] {
            wire.send(frame) { _ in }
        }
        try await Self.waitUntil { (2...11).allSatisfy { frames.reply($0) != nil } }
        for id in 2...11 { #expect(Self.error(frames, id)?["code"] as? String == RemoteAcpmuxWire.unsupported, "\(id)") }
        #expect(client.calls.withLock { $0 }.isEmpty)
    }

    @Test func anObserverNeverForks() async throws {
        let client = FakeClient(readOnly: true)
        let (wire, frames) = try await Self.wire(client, host: "fork-observer")
        wire.send(#"{"jsonrpc":"2.0","id":2,"method":"acp.session.fork","params":{"sessionId":"sub","throughSeq":4}}"#) { _ in }
        try await Self.waitUntil { frames.reply(2) != nil }
        #expect(Self.error(frames, 2)?["code"] as? String == RemoteAcpmuxWire.readOnly)
        #expect(client.calls.withLock { $0 }.isEmpty)
    }

    private static func waitUntil(_ condition: @Sendable () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(condition())
    }
}
