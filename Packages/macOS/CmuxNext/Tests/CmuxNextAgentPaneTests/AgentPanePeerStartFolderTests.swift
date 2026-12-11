import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A new chat on another machine (an ssh peer, `_meta.acpmux.peer`) starts in a folder of that
/// machine: the composer's project picker and the New Tab's location row name one (webviews App.tsx
/// `chooseProject`, newtab `pickMachine`). The relay's folder rule read every `session/new`'s `cwd`
/// from this Mac's disk, so a folder only that machine has was refused (`transport.path_invalid`)
/// before acpmux saw the start, a click or not; and a folder of the same name on this Mac was made
/// canonical here and, on a click, added as a root of this Mac's pane. Now only the folder's shape
/// is checked here, it goes as the page named it, and the peer's acpmux checks it.
@Suite(.serialized)
@MainActor
struct AgentPanePeerStartFolderTests {
    /// A folder no Mac has (a Linux machine's project).
    static let peerOnly = "/home/devbox/projects/api-\(UUID().uuidString)"

    static func start(id: Int = 7, cwd: Any? = nil, peer: String? = "devbox", extra: [String: Any] = [:]) throws -> String {
        var acpmux: [String: Any] = ["harness": "claude"]
        if let peer { acpmux["peer"] = peer }
        var params: [String: Any] = ["mcpServers": [], "_meta": ["acpmux": acpmux]]
        if let cwd { params["cwd"] = cwd }
        params.merge(extra) { $1 }
        let frame: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": "session/new", "params": params]
        return String(decoding: try JSONSerialization.data(withJSONObject: frame, options: [.withoutEscapingSlashes]), as: UTF8.self)
    }

    static func params(_ text: String) -> [String: Any]? {
        ((try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any])?["params"] as? [String: Any]
    }

    static func trust(
        id: Int = 9,
        cwd: Any,
        peer: String? = "devbox",
        level: String? = nil,
        sessionId: String? = nil
    ) throws -> String {
        var params: [String: Any] = ["cwd": cwd]
        if let peer { params["peer"] = peer }
        if let level { params["level"] = level }
        if let sessionId { params["sessionId"] = sessionId }
        let method = level == nil ? "acp.trust.get" : "acp.trust.set"
        let frame: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        return String(decoding: try JSONSerialization.data(withJSONObject: frame, options: [.withoutEscapingSlashes]), as: UTF8.self)
    }

    /// A folder on this Mac, removed by the caller.
    static func macFolder(_ name: String) throws -> String {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("\(name)-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return try #require(AcpmuxPathPolicy.canonical(folder))
    }

    @Test func aFolderOnlyThePeerHasGoesAsNamed() throws {
        let root = try Self.macFolder("peer-start-root")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let scope = AcpmuxPathPolicy.Scope(roots: [root], fillCwd: root, workspaceID: "0f8a2c1e-5b3d-4e6f-9a7b-1c2d3e4f5a6b")
        // `/tmp` is a link on this Mac, and the peer's own `/tmp` is not this Mac's: no rewrite.
        for cwd in [Self.peerOnly, "/tmp", "/srv/a b/ü", "/" + String(repeating: "x", count: AcpmuxPathPolicy.peerFolderMaxBytes - 1)] {
            guard case .success(let checked) = AcpmuxPathPolicy.checkNow(try Self.start(cwd: cwd), scope: scope) else {
                Issue.record("the start on another machine was refused: \(cwd.prefix(60))")
                continue
            }
            let params = try #require(Self.params(checked.text))
            #expect(params["cwd"] as? String == cwd)
            #expect(checked.gestureRootsUsed.isEmpty)
            let acpmux = (params["_meta"] as? [String: Any])?["acpmux"] as? [String: Any]
            #expect(acpmux?["peer"] as? String == "devbox")
            #expect(acpmux?["workspaceId"] == nil, "a peer's workspaces are not this Mac's")
        }
        // The same folder for a chat on this Mac is still refused (not on this disk).
        for peer in [nil, ""] as [String?] {
            guard case .failure(let refusal) = AcpmuxPathPolicy.checkNow(try Self.start(cwd: Self.peerOnly, peer: peer), scope: scope) else {
                Issue.record("a local start in a folder this Mac lacks passed")
                continue
            }
            #expect(refusal.error == .pathInvalid)
        }
    }

    @Test func aFolderOfTheSameNameOnThisMacIsNotOffered() throws {
        let root = try Self.macFolder("peer-start-root")
        let outside = try Self.macFolder("peer-start-outside")
        defer {
            try? FileManager.default.removeItem(atPath: root)
            try? FileManager.default.removeItem(atPath: outside)
        }
        let scope = AcpmuxPathPolicy.Scope(roots: [root], gestureRoots: [outside])
        // A start on the peer: no refusal that would have a click add this Mac's folder as a root,
        // and no gesture root of this Mac's spent.
        guard case .success(let checked) = AcpmuxPathPolicy.checkNow(try Self.start(cwd: outside), scope: scope) else {
            Issue.record("the start on another machine was refused")
            return
        }
        #expect(checked.gestureRootsUsed.isEmpty)
        #expect(Self.params(checked.text)?["cwd"] as? String == outside)
        // On this Mac it stays a folder the person picks (a gesture root).
        guard case .success(let local) = AcpmuxPathPolicy.checkNow(try Self.start(cwd: outside, peer: nil), scope: scope) else {
            Issue.record("refused")
            return
        }
        #expect(local.gestureRootsUsed == [outside])
    }

    @Test func aPeerFolderMustBeOneAbsolutePath() throws {
        let scope = AcpmuxPathPolicy.Scope(roots: [])
        let refused: [Any] = ["", "relative/dir", "~/src", "./x", "/a\u{0}b",
                              "/" + String(repeating: "x", count: AcpmuxPathPolicy.peerFolderMaxBytes),
                              NSNull(), 1, true, ["/a"], ["path": "/a"]]
        for cwd in refused {
            guard case .failure(let refusal) = AcpmuxPathPolicy.checkNow(try Self.start(cwd: cwd), scope: scope) else {
                Issue.record("passed: \(String(describing: cwd).prefix(60))")
                continue
            }
            #expect(refusal.error == .pathInvalid)
            #expect(refusal.requestID == "7")
        }
        // Only the start's own folder is the peer's: a folder anywhere else in it is still this Mac's.
        let server: [String: Any] = ["name": "x", "command": "/bin/echo", "args": [], "env": [], "cwd": Self.peerOnly]
        guard case .failure(let nested) = AcpmuxPathPolicy.checkNow(try Self.start(cwd: Self.peerOnly, extra: ["mcpServers": [server]]),
                                                                    scope: scope) else {
            Issue.record("a nested folder skipped this Mac's check")
            return
        }
        #expect(nested.error == .pathInvalid)
    }

    @Test func peerTrustChecksOnlyShapeAndLocalTrustStillCanonicalizes() throws {
        let scope = AcpmuxPathPolicy.Scope(roots: [])
        let peer = try Self.trust(cwd: Self.peerOnly)
        guard case .success(let checked) = AcpmuxPathPolicy.checkNow(peer, scope: scope) else {
            Issue.record("a valid peer trust folder was refused")
            return
        }
        #expect(Self.params(checked.text)?["cwd"] as? String == Self.peerOnly)
        #expect(Self.params(checked.text)?["peer"] as? String == "devbox")

        for cwd in ["", "relative/project", "~/project", "/a\u{0}b",
                    "/" + String(repeating: "x", count: AcpmuxPathPolicy.peerFolderMaxBytes)] {
            guard case .failure(let refusal) = AcpmuxPathPolicy.checkNow(try Self.trust(cwd: cwd), scope: scope) else {
                Issue.record("malformed peer trust cwd passed: \(cwd.prefix(30))")
                continue
            }
            #expect(refusal.error == .pathInvalid)
        }

        let localFolder = try Self.macFolder("trust-local")
        defer { try? FileManager.default.removeItem(atPath: localFolder) }
        guard case .success(let local) = AcpmuxPathPolicy.checkNow(try Self.trust(cwd: localFolder, peer: nil),
                                                                    scope: AcpmuxPathPolicy.Scope(roots: [localFolder])) else {
            Issue.record("a local trust folder was refused")
            return
        }
        #expect(Self.params(local.text)?["cwd"] as? String == localFolder)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["trusted", "unknown", "untrusted"], [false, true])
    func trustingAPeerFolderStillNeedsAFreshGesture(_ level: String, _ existingChat: Bool) async throws {
        let server = AcpmuxStandInServer()
        server.answer("initialize", with: #"{"protocolVersion":1,"_meta":{"acpmux":{"extensions":["acp.trust.peer-v1"]}}}"#)
        try await server.start()
        defer { server.stop() }
        let inbox = AgentPaneRelayedAllowTests.PageInbox()
        let transport = AgentPaneTransport()
        transport.deliver = { event, done in inbox.deliver(event.frames); done() }
        let id = try await transport.open(AcpmuxConnection(url: server.url, dashboardToken: "t", localAppToken: nil))
        defer { transport.close(connection: id) }
        #expect(await transport.send(connection: id, frames: [#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{}}"#]) == nil)
        _ = await inbox.frame(containing: #""id":0"#)
        let sessionId = existingChat ? "existing-peer-chat" : nil
        if let sessionId {
            // acp.trust.set is optionally session-scoped (policy.json, 7a0b3966f4c): the scope check
            // runs before the gesture check, so a chat outside the pane is refused as out of scope.
            let foreign = try Self.trust(id: 9, cwd: Self.peerOnly, level: level, sessionId: sessionId)
            #expect(await transport.send(connection: id, frames: [foreign]) == .sessionNotInPane)
            #expect(server.peers.first?.frames.contains { $0.contains("acp.trust.set") } != true,
                    "a trust set for a chat outside the pane reached acpmux")
            // The existing chat this case trusts a folder for is the pane's own chat.
            transport.sessions.add(sessionId)
        }
        let asked = try Self.trust(cwd: Self.peerOnly, level: level, sessionId: sessionId)
        let refusal = await transport.send(connection: id, frames: [asked])
        #expect(refusal == .gestureRequired, "peer trust set bypassed the fresh gesture rule")
        #expect(server.peers.first?.frames.contains { $0.contains("acp.trust.set") } != true,
                "a refused peer trust set reached acpmux")

        // The person's fresh Trust click forwards exactly the peer path and owner, without
        // turning that remote folder into a root of this Mac's pane.
        transport.gestures.record(click: true)
        let clicked = try Self.trust(id: 10, cwd: Self.peerOnly, level: level, sessionId: sessionId)
        #expect(await transport.send(connection: id, frames: [clicked]) == nil)
        _ = await inbox.frame(containing: #""id":10"#)
        let forwarded = try #require(server.peers.first?.frames.last(where: { $0.contains("acp.trust.set") }))
        let params = try #require(Self.params(forwarded))
        #expect(params["cwd"] as? String == Self.peerOnly)
        #expect(params["peer"] as? String == "devbox")
        #expect(params["sessionId"] as? String == sessionId)
        #expect(transport.addedRoots.isEmpty, "a peer Trust click added a local root")

        // One gesture authorizes one Trust answer; a retry needs another click.
        let retried = try Self.trust(id: 11, cwd: Self.peerOnly, level: level, sessionId: sessionId)
        #expect(await transport.send(connection: id, frames: [retried]) == .gestureRequired)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func peerTrustRequiresTheConnectedDaemonsCapability(_ supported: Bool) async throws {
        let server = AcpmuxStandInServer()
        if supported {
            server.answer("initialize", with: #"{"protocolVersion":1,"_meta":{"acpmux":{"extensions":["acp.trust.peer-v1"]}}}"#)
        }
        try await server.start()
        defer { server.stop() }
        let inbox = AgentPaneRelayedAllowTests.PageInbox()
        let transport = AgentPaneTransport()
        transport.deliver = { event, done in inbox.deliver(event.frames); done() }
        let id = try await transport.open(AcpmuxConnection(url: server.url, dashboardToken: "t", localAppToken: nil))
        defer { transport.close(connection: id) }
        #expect(await transport.send(connection: id, frames: [#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{}}"#]) == nil)
        _ = await inbox.frame(containing: #""id":0"#)
        for (index, level) in ([nil, "trusted", "unknown", "untrusted"] as [String?]).enumerated() {
            transport.gestures.record(click: true)
            let result = await transport.send(connection: id, frames: [try Self.trust(id: index + 1, cwd: Self.peerOnly, level: level)])
            #expect(result == (supported ? nil : .methodRefused))
            _ = await inbox.frame(containing: "\"id\":\(index + 1)")
        }
        let forwarded = server.peers.first?.frames.filter { $0.contains("acp.trust.") } ?? []
        #expect(forwarded.count == (supported ? 4 : 0), "an older daemon must never receive a peer selector")
        for frame in forwarded {
            #expect(Self.params(frame)?["peer"] as? String == "devbox")
            #expect(Self.params(frame)?["cwd"] as? String == Self.peerOnly)
        }
        #expect(transport.addedRoots.isEmpty)
    }

    @Test func malformedPeerTrustSelectorsAreRefused() throws {
        for peer in [NSNull(), 3, true, ["devbox"], ["name": "devbox"], ""] as [Any] {
            for method in ["acp.trust.get", "acp.trust.set"] {
                let object: [String: Any] = ["method": method, "params": ["cwd": Self.peerOnly, "peer": peer]]
                #expect(AcpmuxPaneMethods.breaksParamsRule(object, modeFields: nil))
            }
        }
        // Local revocation keeps its existing no-gesture behavior.
        for level in ["unknown", "untrusted"] {
            #expect(!AcpmuxPaneMethods.needsGesture(try Self.trust(cwd: "/tmp", peer: nil, level: level), options: AcpmuxPermissionOptions()))
        }
    }

    @Test(.timeLimit(.minutes(1))) func theStartReachesAcpmuxWithThePeersFolder() async throws {
        let server = AcpmuxStandInServer()
        try await server.start()
        defer { server.stop() }
        let root = try Self.macFolder("peer-start-pane")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let inbox = AgentPaneRelayedAllowTests.PageInbox()
        let transport = AgentPaneTransport()
        transport.deliver = { event, done in inbox.deliver(event.frames); done() }
        transport.roots = { [root] }
        let id = try await transport.open(AcpmuxConnection(url: server.url, dashboardToken: "t", localAppToken: nil))
        #expect(await transport.send(connection: id, frames: [#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{}}"#]) == nil)
        let starts = { server.peers.first?.frames.filter { $0.contains("session/new") } ?? [] }

        // A chat on this Mac in that folder is still refused, and never reaches acpmux.
        #expect(await transport.send(connection: id, frames: [try Self.start(id: 1, cwd: Self.peerOnly, peer: nil)]) == .pathInvalid)
        #expect(starts().isEmpty, "\(starts())")

        // The page's start on devbox, in devbox's folder: no click needed for the folder.
        let sent = await transport.send(connection: id, frames: [try Self.start(id: 2, cwd: Self.peerOnly)])
        #expect(sent == nil, "the relay refused the start on another machine in its own folder")
        guard sent == nil else { return }
        _ = await inbox.frame(containing: #""id":2"#)
        let params = try #require(starts().first.flatMap(Self.params))
        #expect(params["cwd"] as? String == Self.peerOnly)
        #expect(((params["_meta"] as? [String: Any])?["acpmux"] as? [String: Any])?["peer"] as? String == "devbox")
        #expect(transport.addedRoots.isEmpty, "a peer's folder became a root of this Mac's pane")

        // The person's click on a start in a folder of the same name on this Mac, outside its roots:
        // the start goes to devbox and the click adds no root of this Mac's pane.
        let outside = try Self.macFolder("peer-start-outside")
        defer { try? FileManager.default.removeItem(atPath: outside) }
        transport.gestures.record()
        #expect(await transport.send(connection: id, frames: [try Self.start(id: 3, cwd: outside)]) == nil)
        _ = await inbox.frame(containing: #""id":3"#)
        #expect(starts().count == 2)
        #expect(transport.addedRoots.isEmpty, "the click made a peer's folder a root of this Mac's pane")
        // The same click on a start on this Mac still adds that folder (the person typed it).
        transport.gestures.record()
        #expect(await transport.send(connection: id, frames: [try Self.start(id: 4, cwd: outside, peer: nil)]) == nil)
        #expect(transport.addedRoots == [outside])
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["workspace", "agent-home", "none"])
    func aPeerWithoutAFolderReachesAcpmuxWithoutALocalDefault(_ fallback: String) async throws {
        let server = AcpmuxStandInServer()
        try await server.start()
        defer { server.stop() }
        let root = try Self.macFolder("peer-default-pane")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let home = AgentHome(base: root + "/agent-home")
        let inbox = AgentPaneRelayedAllowTests.PageInbox()
        let transport = AgentPaneTransport()
        transport.deliver = { event, done in inbox.deliver(event.frames); done() }
        transport.roots = { fallback == "workspace" ? [root] : [] }
        transport.primaryRoot = { fallback == "workspace" ? root : nil }
        transport.agentHome = { fallback == "agent-home" ? AgentHomeFill(home: home, workspace: "peer-default") : nil }
        let id = try await transport.open(AcpmuxConnection(url: server.url, dashboardToken: "t", localAppToken: nil))
        defer { transport.close(connection: id) }
        #expect(await transport.send(connection: id, frames: [#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{}}"#]) == nil)

        let sent = await transport.send(connection: id, frames: [try Self.start(id: 1)])
        #expect(sent == nil, "a peer chooses its default folder without needing a local folder")
        guard sent == nil else { return }
        _ = await inbox.frame(containing: #""id":1"#)
        let forwarded = try #require(server.peers.first?.frames.first { $0.contains("session/new") })
        let params = try #require(Self.params(forwarded))
        #expect(params["cwd"] == nil, "the native transport must not send this Mac's folder to the peer")
        let acpmux = (params["_meta"] as? [String: Any])?["acpmux"] as? [String: Any]
        #expect(acpmux?["peer"] as? String == "devbox")
        #expect(transport.addedRoots.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: home.path(for: "peer-default") ?? ""))
    }
}
