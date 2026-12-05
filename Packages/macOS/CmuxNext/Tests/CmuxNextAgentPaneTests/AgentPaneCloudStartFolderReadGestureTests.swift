import Foundation
import Testing
@testable import CmuxNextAgentPane

/// cmux#74726 (Nightly 2026-12-04 16:31): a New Tab page with Cloud picked starts in the last Cloud chat's folder,
/// which the new tab's roots do not hold. The page reads that folder's agents and start mode
/// (`_acpmux/harnesses`, `_acpmux/start_mode`) as the person sends; the read's folder check spent the Send's only
/// gesture to make the folder a root, so the Cloud start right after it had none and came back
/// `transport.gesture_required`: "Click the choice again to apply it." and "Cloud isn't available for this chat".
/// The gesture the read spent goes on to the start, once, as a folder pick's does.
@Suite(.serialized)
@MainActor
struct AgentPaneCloudStartFolderReadGestureTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    @MainActor private final class Starts { var seen: [AgentPaneCloudStart] = [] }

    private struct Pane {
        let server: AcpmuxStandInServer
        let model: AgentPaneModel
        let folder: String
        let base: URL
        let id: Int
    }

    /// A pane whose own root is not `folder`, connected to a stand-in acpmux, that runs every Cloud start it is given.
    private func pane(_ starts: Starts) async throws -> Pane {
        let server = AcpmuxStandInServer()
        try await server.start()
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("cloud-folder-read-\(UUID().uuidString)")
        let created = base.appendingPathComponent("cmuxterm-hq").path
        let rooted = base.appendingPathComponent("workspace").path
        for path in [created, rooted] { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
        let inbox = AgentPaneRelayedAllowTests.PageInbox()
        let transport = AgentPaneTransport(limits: AgentPaneTransport.Limits())
        transport.promptJournal = nil
        transport.deliver = { event, done in inbox.deliver(event.frames); done() }
        let model = AgentPaneModel(host: NoHost(), transport: transport)
        let root = AcpmuxPathPolicy.canonical(rooted) ?? rooted
        transport.roots = { [root] }
        transport.homeFolder = "/nonexistent-home-\(UUID().uuidString)"
        model.onCloudStartChat = { start in
            starts.seen.append(start)
            return AgentPaneReply.success(["machine": "cloud-1"])
        }
        let id = try await transport.open(AcpmuxConnection(url: server.url, dashboardToken: "t", localAppToken: nil))
        #expect(await transport.send(connection: id, frames: [#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{}}"#]) == nil)
        return Pane(server: server, model: model, folder: AcpmuxPathPolicy.canonical(created) ?? created, base: base, id: id)
    }

    private func readStartMode(_ pane: Pane, id: Int) async -> AgentPaneTransportError? {
        let frame = #"{"jsonrpc":"2.0","id":\#(id),"method":"_acpmux/start_mode","params":{"harness":"claude","cwd":"\#(pane.folder)"}}"#
        return await pane.model.transport.send(connection: pane.id, frames: [frame])
    }

    private func startInCloud(_ pane: Pane) async -> [String: Any] {
        await pane.model.respond(to: AgentPaneRequest(body: ["method": "cloud.startChat", "params": [
            "task": "1+1", "cwd": pane.folder, "harness": "claude", "key": UUID().uuidString,
        ] as [String: Any]]))
    }

    private static func code(_ reply: [String: Any]) -> String? { (reply["error"] as? [String: Any])?["code"] as? String }

    @Test func aCloudStartAfterAFolderReadThatSpentTheSendsGestureStarts() async throws {
        let starts = Starts()
        let pane = try await pane(starts)
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }

        // The person's Enter, then the page's read of the Cloud folder's start mode: its folder check spends the gesture.
        pane.model.transport.gestures.record()
        #expect(await readStartMode(pane, id: 1) == nil)
        #expect(pane.model.transport.addedRoots == [pane.folder])
        #expect(!pane.model.transport.gestures.isAvailable, "the test needs the read to have spent the Send's gesture")

        let reply = await startInCloud(pane)
        #expect(reply["ok"] as? Bool == true, "refused: \(Self.code(reply) ?? "-")")
        #expect(starts.seen.map(\.cwd) == [pane.folder])

        // Still one start per gesture: the start spent the read's credit, and nothing is left for another.
        let transport = pane.model.transport
        #expect(transport.pickCredit.take(connection: transport.current, now: transport.gestures.uptime, lifetime: AgentPaneUserGestures.lifetime) == nil)
        #expect(!transport.gestures.isAvailable)
    }

    /// A read that needed no gesture (its folder already a root, or none outside) leaves nothing for a start.
    @Test func aReadThatSpentNoGestureLeavesTheStartNone() async throws {
        let starts = Starts()
        let pane = try await pane(starts)
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }

        // No gesture: the read is refused and grants nothing.
        #expect(await readStartMode(pane, id: 1) == .pathOutsideRoots)
        #expect(Self.code(await startInCloud(pane)) == "transport.gesture_required")
        #expect(starts.seen.isEmpty)
    }
}
