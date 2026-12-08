import Foundation
import Testing
@testable import CmuxNextAgentPane

/// cmux#74853: the composer's Send of a new chat on this Mac in a folder outside the pane's roots
/// (cmuxterm-hq, picked in the folder menu) came back "Couldn't start Claude Code: This folder is
/// outside the folders this pane may use." The relay let such a `session/new` through only while
/// the Send's gesture was still unspent and under 30 s old, and other frames of the same Send spend
/// it first (a held Bypass permissions or effort pick's `transport.gesture`, a folder pick's
/// `workspace.useFolder`), or a loaded Mac delivers the start late. A new chat on this Mac now
/// starts in any folder under home with no gesture; home, above home and every other frame keep
/// their rules.
@Suite(.serialized)
@MainActor
struct AgentPaneLocalStartAnyFolderTests {
    final class Clock { var now: TimeInterval = 1000 }

    struct Pane {
        let server: AcpmuxStandInServer
        let transport: AgentPaneTransport
        let inbox: AgentPaneRelayedAllowTests.PageInbox
        let clock: Clock
        /// A folder of the pane's own (its workspace).
        let root: String
        /// A project folder outside every root of the pane.
        let outside: String
        let base: URL
        let id: Int
    }

    private func pane() async throws -> Pane {
        let server = AcpmuxStandInServer()
        try await server.start()
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("any-folder-\(UUID().uuidString)")
        func folder(_ name: String) throws -> String {
            let path = base.appendingPathComponent(name).path
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            return AcpmuxPathPolicy.canonical(path) ?? path
        }
        let root = try folder("workspace")
        let outside = try folder("cmuxterm-hq")
        let clock = Clock()
        let inbox = AgentPaneRelayedAllowTests.PageInbox()
        let transport = AgentPaneTransport(limits: AgentPaneTransport.Limits(), gestures: AgentPaneUserGestures(now: { clock.now }))
        transport.promptJournal = nil
        transport.deliver = { event, done in inbox.deliver(event.frames); done() }
        transport.roots = { [root] }
        transport.primaryRoot = { root }
        transport.homeFolder = "/nonexistent-home-\(UUID().uuidString)"
        let id = try await transport.open(AcpmuxConnection(url: server.url, dashboardToken: "t", localAppToken: nil))
        #expect(await transport.send(connection: id, frames: [#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{}}"#]) == nil)
        return Pane(server: server, transport: transport, inbox: inbox, clock: clock, root: root, outside: outside, base: base, id: id)
    }

    private func start(_ pane: Pane, id: Int, in cwd: String, harness: String = "claude") async -> AgentPaneTransportError? {
        let frame = #"{"jsonrpc":"2.0","id":\#(id),"method":"session/new","params":{"cwd":"\#(cwd)","mcpServers":[],"_meta":{"acpmux":{"harness":"\#(harness)"}}}}"#
        let error = await pane.transport.send(connection: pane.id, frames: [frame])
        if error == nil { _ = await pane.inbox.frame(containing: #""id":\#(id)"#) }
        return error
    }

    /// The cwd of the last `session/new` that reached acpmux (the relay renumbers request ids, so not by `id`).
    private func forwardedCwd(_ pane: Pane, id _: Int) -> String? {
        let frame = pane.server.peers.first?.frames.last { $0.contains("session/new") }
        let object = frame.flatMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
        return (object?["params"] as? [String: Any])?["cwd"] as? String
    }

    @Test(.timeLimit(.minutes(1))) func aNewChatStartsInAFolderOutsideTheRootsWithNoGesture() async throws {
        let pane = try await pane()
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }
        #expect(!pane.transport.gestures.isAvailable)
        #expect(await start(pane, id: 1, in: pane.outside) == nil, "the composer's Send was refused: transport.path_outside_roots")
        #expect(forwardedCwd(pane, id: 1) == pane.outside)
        #expect(pane.transport.addedRoots == [pane.outside])
        // Its first prompt goes too.
        let prompt = #"{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"sessionId":"s-new","prompt":[{"type":"text","text":"hi"}],"_meta":{"acpmux":{"promptId":"p-2"}}}}"#
        #expect(await pane.transport.send(connection: pane.id, frames: [prompt]) == nil)
    }

    /// The screenshot's Send: Bypass permissions and an effort held for the new chat, whose
    /// `transport.gesture` spent the Send's one gesture before its `session/new` arrived.
    @Test(.timeLimit(.minutes(1))) func aGestureAHeldPickSpentFirstDoesNotRefuseTheStart() async throws {
        let pane = try await pane()
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }
        pane.transport.gestures.record()
        let intent = try #require(AgentPaneGestureIntent(gestureParams: [
            "intent": ["method": "session/set_mode", "params": ["modeId": "bypassPermissions"]] as [String: Any],
        ]))
        #expect(pane.transport.reserveGesture(intent) != nil)
        #expect(!pane.transport.gestures.isAvailable, "the test needs the held pick to have spent the Send's gesture")
        #expect(await start(pane, id: 1, in: pane.outside) == nil)
        #expect(forwardedCwd(pane, id: 1) == pane.outside)
    }

    /// A loaded Mac: the start reaches the relay past the gesture's 30 s.
    @Test(.timeLimit(.minutes(1))) func aStartPastTheGesturesLifetimeIsNotRefused() async throws {
        let pane = try await pane()
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }
        pane.transport.gestures.record()
        pane.clock.now += AgentPaneUserGestures.lifetime * 3
        #expect(await start(pane, id: 1, in: pane.outside) == nil)
        #expect(forwardedCwd(pane, id: 1) == pane.outside)
    }

    /// A project of the New Tab page's scan (a gesture root) starts with no gesture as well.
    @Test(.timeLimit(.minutes(1))) func aScannedProjectStartsWithNoGesture() async throws {
        let pane = try await pane()
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }
        pane.transport.gestureRoots = { [pane.outside] }
        #expect(await start(pane, id: 1, in: pane.outside) == nil)
        #expect(pane.transport.addedRoots == [pane.outside])
    }

    /// The home folder and above it keep their question: never a root by a start alone.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func theHomeFolderAndAboveStayRefused(above: Bool) async throws {
        let pane = try await pane()
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }
        pane.transport.homeFolder = above ? pane.outside + "/me" : pane.outside
        if above { try FileManager.default.createDirectory(atPath: pane.outside + "/me", withIntermediateDirectories: true) }
        pane.transport.gestures.record()
        #expect(await start(pane, id: 1, in: pane.outside) == .pathOutsideRoots)
        #expect(pane.transport.addedRoots.isEmpty)
    }

    /// Only a new chat's start is free: a trust answer for a folder outside the roots still needs
    /// the person's click.
    @Test(.timeLimit(.minutes(1))) func otherFramesKeepTheirRule() async throws {
        let pane = try await pane()
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }
        let trust = #"{"jsonrpc":"2.0","id":1,"method":"acp.trust.set","params":{"cwd":"\#(pane.outside)","sessionId":"chat-1","level":"trusted"}}"#
        #expect(await pane.transport.send(connection: pane.id, frames: [trust]) != nil)
        #expect(pane.server.peers.first?.frames.contains { $0.contains("acp.trust.set") } != true)
        #expect(pane.transport.addedRoots.isEmpty)
    }
}
