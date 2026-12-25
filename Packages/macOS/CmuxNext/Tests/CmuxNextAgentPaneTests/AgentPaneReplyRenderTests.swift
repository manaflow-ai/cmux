@testable import CmuxNextAgentPane
import Foundation
import Testing

@MainActor
struct AgentPaneReplyRenderTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    @MainActor private struct Rig {
        let model: AgentPaneModel
        let folder: URL
        let home: URL
        let project: URL

        func load(_ path: String) async -> [String: Any] {
            await model.respond(to: AgentPaneRequest(body: ["method": "render.load", "params": ["path": path]]))
        }
    }

    private static func rig() throws -> Rig {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("reply-render-load-\(UUID().uuidString)", isDirectory: true)
        let home = folder.appendingPathComponent("home", isDirectory: true)
        let project = home.appendingPathComponent("project", isDirectory: true)
        for directory in [home, project, home.appendingPathComponent(".ssh", isDirectory: true)] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let model = AgentPaneModel(host: NoHost())
        model.workspaceRoots = { [project.path] }
        model.replyLinks.home = home.path
        return Rig(model: model, folder: folder, home: home, project: project)
    }

    private static func errorCode(_ reply: [String: Any]) -> String? {
        (reply["error"] as? [String: Any])?["code"] as? String
    }

    @Test func theRequestTakesOnlyAPathAndIsPassive() {
        let request = AgentPaneReplyRequest(method: "render.load", params: ["path": "/tmp/card.html"])
        #expect(request == .loadRender("/tmp/card.html"))
        #expect(request?.isPassive == true)
        #expect(AgentPaneReplyRequest.methods.contains("render.load"))
        #expect(AgentPaneReplyRequest(method: "render.load", params: ["path": "/tmp/card.html", "extra": 1]) == nil)
        #expect(AgentPaneReplyRequest(method: "render.load", params: [:]) == nil)
        #expect(AgentPaneReplyRequest(method: "render.load", params: ["path": ""]) == nil)
    }

    @Test func readsLocalHtmlFileInsideProject() async throws {
        let rig = try Self.rig()
        defer { try? FileManager.default.removeItem(at: rig.folder) }
        let card = rig.project.appendingPathComponent("preview.html")
        let html = "<!doctype html><title>Card</title><div>ok</div>"
        try html.write(to: card, atomically: true, encoding: .utf8)

        let reply = await rig.load(card.path)
        #expect(Self.errorCode(reply) == nil, "\(reply)")
        #expect((reply["value"] as? [String: Any])?["html"] as? String == html)
    }

    @Test func refusesNonHtmlDeniedAndOversizedFiles() async throws {
        let rig = try Self.rig()
        defer { try? FileManager.default.removeItem(at: rig.folder) }

        let txt = rig.project.appendingPathComponent("notes.txt")
        try "plain text".write(to: txt, atomically: true, encoding: .utf8)
        #expect(Self.errorCode(await rig.load(txt.path)) != nil)

        let secret = rig.home.appendingPathComponent(".ssh/leak.html")
        try "<html>secret</html>".write(to: secret, atomically: true, encoding: .utf8)
        #expect(Self.errorCode(await rig.load(secret.path)) == AgentPaneReplyError.pathDenied.rawValue)

        let huge = rig.project.appendingPathComponent("huge.html")
        try String(repeating: "a", count: AgentPaneReplyRender.maximumBytes + 1).write(to: huge, atomically: true, encoding: .utf8)
        #expect(Self.errorCode(await rig.load(huge.path)) != nil)
    }
}
