import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Picking an agent model with an effort/mode combo (for example Antigravity's Gemini + High)
/// reserves a `transport.gesture` ticket (`session/set_config_option` / `session/set_mode`) in the
/// same click as `session/new`. Before, reserving that ticket spent the click's gesture before
/// `session/new` reached the folder check, so `session/new` failed with `transport.path_outside_roots`
/// ("This folder is outside the folders this pane may use.") until the user clicked Retry.
///
/// Also covers:
/// - `AgentPaneModel.roots()` including the active session's daemon-reported folder (e.g. after
///   spare-pool adoption clears `handshakeCwd`);
/// - `workspace.useFolder` capturing its gesture before awaiting `resolve(path)`;
/// - `pickCredit` covering extra folders (`additionalDirectories`) on the chat's `session/new`.
@Suite(.serialized)
@MainActor
struct AgentPaneHeldPickStartFolderTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    final class Clock { var now: TimeInterval = 1000 }

    struct Rig {
        let server: AcpmuxStandInServer
        let model: AgentPaneModel
        let inbox: AgentPaneRelayedAllowTests.PageInbox
        let clock: Clock
        let root: String
        let outside: String
        let extra: String
        let home: String
        let base: URL
        let id: Int

        func cleanUp() {
            model.transport.close(connection: id)
            server.stop()
            try? FileManager.default.removeItem(at: base)
        }
    }

    private func makeRig(gestureRoot: Bool = false) async throws -> Rig {
        let server = AcpmuxStandInServer()
        try await server.start()
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("held-pick-start-\(UUID().uuidString)")
        func makeDir(_ name: String) throws -> String {
            let path = base.appendingPathComponent(name).path
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            return AcpmuxPathPolicy.canonical(path) ?? path
        }
        let root = try makeDir("workspace")
        let outside = try makeDir("recent-project")
        let extra = try makeDir("extra-folder")
        let home = try makeDir("fake-home")
        let clock = Clock()
        let inbox = AgentPaneRelayedAllowTests.PageInbox()
        let transport = AgentPaneTransport(
            limits: AgentPaneTransport.Limits(),
            gestures: AgentPaneUserGestures(now: { clock.now })
        )
        transport.promptJournal = nil
        transport.webModes = { _, _, _ in AcpmuxWebModes(modeFields: [], freeConfigIds: ["thought_level"], asks: true) }
        transport.deliver = { event, done in inbox.deliver(event.frames); done() }
        let model = AgentPaneModel(host: NoHost(), transport: transport)
        transport.roots = { [root] }
        transport.gestureRoots = { gestureRoot ? [outside] : [] }
        transport.homeFolder = home
        let id = try await transport.open(AcpmuxConnection(url: server.url, dashboardToken: "t", localAppToken: nil))
        #expect(await transport.send(connection: id, frames: [#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{}}"#]) == nil)
        _ = await inbox.frame(containing: #""id":0"#)
        return Rig(server: server, model: model, inbox: inbox, clock: clock,
                   root: root, outside: outside, extra: extra, home: home, base: base, id: id)
    }

    private func sessionNew(_ cwd: String, id: Int, extra: [String] = []) throws -> String {
        var params: [String: Any] = ["cwd": cwd, "mcpServers": [Any]()]
        if !extra.isEmpty { params["additionalDirectories"] = extra }
        let frame: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": "session/new", "params": params]
        return String(decoding: try JSONSerialization.data(withJSONObject: frame, options: [.withoutEscapingSlashes]), as: UTF8.self)
    }

    @Test(.timeLimit(.minutes(1)))
    func aHeldEffortPickStillAllowsLocalSessionNewInAnOutsideFolder() async throws {
        let rig = try await makeRig()
        defer { rig.cleanUp() }
        let transport = rig.model.transport

        // One click on an Antigravity model + effort combo reserves the effort ticket first.
        transport.gestures.record(click: true)
        let effortIntent = try #require(AgentPaneGestureIntent(gestureParams: [
            "intent": ["method": "session/set_config_option", "params": ["configId": "effort", "value": "high"]],
        ]))
        let ticket = try #require(transport.reserveGesture(effortIntent))
        #expect(!transport.gestures.isAvailable, "the held effort ticket spent the live click")

        // The same click's `session/new` in a recent project outside roots still passes.
        #expect(await transport.send(connection: rig.id, frames: [try sessionNew(rig.outside, id: 1)]) == nil)
        _ = await rig.inbox.frame(containing: #""id":1"#)
        #expect(transport.addedRoots.contains(rig.outside))

        // Once the session opens, the reserved effort ticket still redeems under Antigravity's alias.
        let setEffort = #"{"jsonrpc":"2.0","id":2,"method":"session/set_config_option","params":{"sessionId":"s-new","configId":"thought_level","value":"high","_meta":{"cmuxGesture":"\#(ticket)"}}}"#
        #expect(await transport.send(connection: rig.id, frames: [setEffort]) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aHeldModePickStillAllowsLocalSessionNewInAGestureRoot() async throws {
        let rig = try await makeRig(gestureRoot: true)
        defer { rig.cleanUp() }
        let transport = rig.model.transport

        transport.gestures.record(click: true)
        let modeIntent = try #require(AgentPaneGestureIntent(gestureParams: [
            "intent": ["method": "session/set_mode", "params": ["modeId": "default"]],
        ]))
        #expect(transport.reserveGesture(modeIntent) != nil)

        #expect(await transport.send(connection: rig.id, frames: [try sessionNew(rig.outside, id: 1)]) == nil)
        _ = await rig.inbox.frame(containing: #""id":1"#)
        #expect(transport.addedRoots.contains(rig.outside))
    }

    @Test(.timeLimit(.minutes(1)))
    func aHeldPickCreditNeverGrantsHomeOrUnrelatedFramesOrTwoStarts() async throws {
        let rig = try await makeRig()
        defer { rig.cleanUp() }
        let transport = rig.model.transport

        func reserveEffort() throws -> String? {
            let intent = try #require(AgentPaneGestureIntent(gestureParams: [
                "intent": ["method": "session/set_config_option", "params": ["configId": "effort", "value": "low"]],
            ]))
            return transport.reserveGesture(intent)
        }

        // 1. Cannot authorize a second held-pick reservation (no piggybacking mode/config picks).
        transport.gestures.record(click: true)
        #expect(try reserveEffort() != nil)
        let modeIntent = try #require(AgentPaneGestureIntent(gestureParams: [
            "intent": ["method": "session/set_mode", "params": ["modeId": "bypassPermissions"]],
        ]))
        #expect(transport.reserveGesture(modeIntent) == nil)

        // 2. Never grants the home folder.
        #expect(await transport.send(connection: rig.id, frames: [try sessionNew(rig.home, id: 1)]) == .pathOutsideRoots)
        #expect(!transport.addedRoots.contains(rig.home))

        // 3. Never authorizes non-start frames (such as `acp.trust.set`) outside roots.
        let trust = #"{"jsonrpc":"2.0","id":2,"method":"acp.trust.set","params":{"cwd":"\#(rig.outside)","sessionId":"s-1","level":"trusted"}}"#
        #expect(await transport.send(connection: rig.id, frames: [trust]) == .pathOutsideRoots)

        // 4. Single-use: grants one `session/new`, never a second in another outside folder.
        #expect(await transport.send(connection: rig.id, frames: [try sessionNew(rig.outside, id: 3)]) == nil)
        _ = await rig.inbox.frame(containing: #""id":3"#)
        #expect(await transport.send(connection: rig.id, frames: [try sessionNew(rig.extra, id: 4)]) == .pathOutsideRoots)

        // 5. Expires after `AgentPaneUserGestures.lifetime`.
        transport.gestures.record(click: true)
        #expect(try reserveEffort() != nil)
        rig.clock.now += AgentPaneUserGestures.lifetime + 1
        #expect(await transport.send(connection: rig.id, frames: [try sessionNew(rig.extra, id: 5)]) == .pathOutsideRoots)
    }

    @Test(.timeLimit(.minutes(1)))
    func aFolderPickCreditCoversAdditionalDirectoriesOnSessionNew() async throws {
        let rig = try await makeRig()
        defer { rig.cleanUp() }
        let transport = rig.model.transport

        transport.gestures.record(click: true)
        let reply = await rig.model.respond(to: .useFolder(rig.outside, confirm: false))
        #expect((reply["value"] as? [String: Any])?["status"] as? String == "ok")
        #expect(!transport.gestures.isAvailable, "useFolder spent the live click into pickCredit")

        let frame = try sessionNew(rig.outside, id: 1, extra: [rig.extra])
        #expect(await transport.send(connection: rig.id, frames: [frame]) == nil)
        _ = await rig.inbox.frame(containing: #""id":1"#)
        #expect(transport.addedRoots.contains(rig.outside))
        #expect(transport.addedRoots.contains(rig.extra))
    }

    @Test(.timeLimit(.minutes(1)))
    func aSlowUseFolderResolveStillGrantsThePickedFolder() async throws {
        let rig = try await makeRig()
        defer { rig.cleanUp() }
        let transport = rig.model.transport

        // Simulate a slow daemon resolve exceeding the gesture lifetime while in flight.
        rig.model.startFolders.resolve = { proposed in
            rig.clock.now += AgentPaneUserGestures.lifetime * 2
            return AgentPaneStartFolder(kind: .seed, cwd: proposed, agentHome: nil)
        }
        transport.gestures.record(click: true)
        let reply = await rig.model.respond(to: .useFolder(rig.outside, confirm: false))
        #expect((reply["value"] as? [String: Any])?["status"] as? String == "ok")
        #expect(transport.addedRoots.contains(rig.outside))

        // A script's `useFolder` without a gesture before `resolve` cannot steal a later click.
        rig.model.startFolders.resolve = { proposed in
            transport.gestures.record(click: true)
            return AgentPaneStartFolder(kind: .seed, cwd: proposed, agentHome: nil)
        }
        let ungestured = await rig.model.respond(to: .useFolder(rig.extra, confirm: false))
        #expect((ungestured["value"] as? [String: Any])?["status"] as? String == "ok")
        #expect(!transport.addedRoots.contains(rig.extra))
    }

    @Test(.timeLimit(.minutes(1)))
    func anActiveSessionsFolderIsIncludedInModelRoots() async throws {
        let rig = try await makeRig()
        defer { rig.cleanUp() }
        let model = rig.model
        let transport = model.transport
        // Wire `transport.roots` to `model.roots()` as `AgentPaneModel.init` does.
        transport.roots = { [weak model] in model?.roots() ?? [] }

        // Spare-pool adoption opens an existing session with `handshakeCwd == nil` and `workspaceRoots` empty.
        model.adoptNewTab(AgentPaneNewTab(kind: .agent, home: rig.home))
        model.hasHandshake = true
        #expect(model.adoptSpareSession("s-adopted"))
        #expect(model.handshakeCwd == nil)
        transport.sessions.observeFolder([
            "jsonrpc": "2.0",
            "id": 1,
            "result": ["session": ["sessionId": "s-adopted", "cwd": rig.outside]],
        ], replyTo: "_acpmux/attach")

        // Switching harness in that chat sends `session/new` in its folder without needing a gesture.
        #expect(model.roots().contains(rig.outside))
        #expect(await transport.send(connection: rig.id, frames: [try sessionNew(rig.outside, id: 1)]) == nil)
        _ = await rig.inbox.frame(containing: #""id":1"#)

        // An active session in the home folder never makes the home folder a root.
        transport.sessions.observeFolder([
            "jsonrpc": "2.0",
            "id": 2,
            "result": ["session": ["sessionId": "s-adopted", "cwd": rig.home]],
        ], replyTo: "_acpmux/attach")
        #expect(await transport.send(connection: rig.id, frames: [try sessionNew(rig.home, id: 2)]) == .pathOutsideRoots)
    }
}
