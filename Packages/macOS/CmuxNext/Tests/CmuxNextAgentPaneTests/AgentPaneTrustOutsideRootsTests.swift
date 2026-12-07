import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A chat opened from the CLI (`cmux agents chat new --cwd F`) lands in a workspace whose roots
/// need not hold F (cmux#66062). The pane's read of F's trust answer was refused there
/// (`transport.path_outside_roots`), so a stale question stayed on screen; and the person's Trust
/// click on it was spent twice, once making F a root and again by the gesture rule of
/// `acp.trust.set`, so it failed with "Couldn't save that. Try again." A read is now held to the
/// folder's shape only, and one click both adds the folder and saves the answer.
@Suite(.serialized)
@MainActor
struct AgentPaneTrustOutsideRootsTests {
    static func trust(id: Int, cwd: String, level: String? = nil) throws -> String {
        var params: [String: Any] = ["cwd": cwd, "sessionId": "chat-1"]
        if let level { params["level"] = level }
        let method = level == nil ? "acp.trust.get" : "acp.trust.set"
        let frame: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        return String(decoding: try JSONSerialization.data(withJSONObject: frame, options: [.withoutEscapingSlashes]), as: UTF8.self)
    }

    static func params(_ text: String) -> [String: Any]? {
        ((try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any])?["params"] as? [String: Any]
    }

    @Test func aTrustReadOutsideTheRootsPassesAsNamed() throws {
        let root = try AgentPanePeerStartFolderTests.macFolder("trust-read-root")
        let outside = try AgentPanePeerStartFolderTests.macFolder("trust-read-outside")
        defer {
            try? FileManager.default.removeItem(atPath: root)
            try? FileManager.default.removeItem(atPath: outside)
        }
        let scope = AcpmuxPathPolicy.Scope(roots: [root], fillCwd: root)
        // A folder outside the roots, one this Mac lacks, and a link: each read goes as named.
        for cwd in [outside, "/no/such/folder-\(UUID().uuidString)", "/tmp"] {
            guard case .success(let checked) = AcpmuxPathPolicy.checkNow(try Self.trust(id: 1, cwd: cwd), scope: scope) else {
                Issue.record("a trust read was refused: \(cwd)")
                continue
            }
            #expect(Self.params(checked.text)?["cwd"] as? String == cwd)
            #expect(checked.gestureRootsUsed.isEmpty)
        }
        // A path that is not a folder's shape is still refused.
        guard case .failure(let refusal) = AcpmuxPathPolicy.checkNow(try Self.trust(id: 2, cwd: "relative/folder"), scope: scope) else {
            Issue.record("a relative trust read passed")
            return
        }
        #expect(refusal.error == .pathInvalid)
        // A write is still held to the roots: only a gesture adds its folder.
        guard case .failure(let write) = AcpmuxPathPolicy.checkNow(try Self.trust(id: 3, cwd: outside, level: "trusted"), scope: scope) else {
            Issue.record("a trust write outside the roots passed without a gesture")
            return
        }
        #expect(write.error == .pathOutsideRoots)
    }

    @Test(.timeLimit(.minutes(1))) func oneTrustClickOnAFolderOutsideTheRootsSavesIt() async throws {
        let server = AcpmuxStandInServer()
        try await server.start()
        defer { server.stop() }
        let root = try AgentPanePeerStartFolderTests.macFolder("trust-click-root")
        let outside = try AgentPanePeerStartFolderTests.macFolder("trust-click-outside")
        defer {
            try? FileManager.default.removeItem(atPath: root)
            try? FileManager.default.removeItem(atPath: outside)
        }
        let inbox = AgentPaneRelayedAllowTests.PageInbox()
        let transport = AgentPaneTransport()
        transport.deliver = { event, done in inbox.deliver(event.frames); done() }
        transport.roots = { [root] }
        // The question names the pane's own chat: a trust frame that names a session outside the pane's is
        // refused (`transport.session_not_in_pane`, policy.json `optionally_session_scoped`).
        transport.sessions.add("chat-1")
        let id = try await transport.open(AcpmuxConnection(url: server.url, dashboardToken: "t", localAppToken: nil))
        defer { transport.close(connection: id) }
        #expect(await transport.send(connection: id, frames: [#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{}}"#]) == nil)
        _ = await inbox.frame(containing: #""id":0"#)

        // The read needs no gesture and no root.
        let read = try Self.trust(id: 1, cwd: outside)
        let readSent = await transport.send(connection: id, frames: [read])
        #expect(readSent == nil)
        _ = await inbox.frame(containing: #""id":1"#)
        #expect(transport.addedRoots.isEmpty, "a read made its folder a root")

        // With no click, Trust is refused.
        #expect(await transport.send(connection: id, frames: [try Self.trust(id: 2, cwd: outside, level: "trusted")]) != nil)
        #expect(server.peers.first?.frames.contains { $0.contains("acp.trust.set") } != true)

        // One click: the folder becomes a root and the answer reaches acpmux.
        transport.gestures.record(click: true)
        let save = try Self.trust(id: 3, cwd: outside, level: "trusted")
        let saveSent = await transport.send(connection: id, frames: [save])
        #expect(saveSent == nil)
        _ = await inbox.frame(containing: #""id":3"#)
        let forwarded = try #require(server.peers.first?.frames.last(where: { $0.contains("acp.trust.set") }))
        #expect(Self.params(forwarded)?["cwd"] as? String == outside)
        #expect(transport.addedRoots.contains(outside))

        // The click is spent: another Trust needs another one.
        #expect(await transport.send(connection: id, frames: [try Self.trust(id: 4, cwd: outside, level: "trusted")]) == .gestureRequired)
    }
}
