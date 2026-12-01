@testable import CmuxNextAgentPane
@testable import CmuxNextPages
import CmuxNextSettings
import Foundation
import AppKit
import Testing

/// A chat on another machine never touches this Mac's files (cx-k21v): its agent names paths on
/// that machine, and a path here with the same spelling is not its file. Every path request the
/// page makes for such a chat (where its paths are, an image's thumbnail, a video, Open of a file
/// or a folder, a file chip's drag, an image's Reveal) is refused before any lookup of the path
/// here, whether the model has marked the chat remote or only its connection is.
@MainActor @Suite(.serialized)
struct AgentPaneRemoteChatPathTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    /// Counts each time the host looks up this Mac's folders, which every path lookup does first.
    @MainActor private final class Lookups {
        var count = 0
    }

    @MainActor private struct Rig {
        let model: AgentPaneModel
        let folder: URL
        let home: URL
        let outside: URL
        let project: URL
        let lookups = Lookups()
    }

    private static func rig() throws -> Rig {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-chat-paths-\(UUID().uuidString)", isDirectory: true)
        let home = folder.appendingPathComponent("home", isDirectory: true)
        let outside = folder.appendingPathComponent("tmp-logs", isDirectory: true)
        let project = home.appendingPathComponent("project", isDirectory: true)
        for directory in [home, outside, project, home.appendingPathComponent(".ssh", isDirectory: true)] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let model = AgentPaneModel(host: NoHost())
        model.replyLinks.home = home.path
        // `open` would show any outside path; a remote chat still gets nothing from this Mac.
        model.replyLinks.settings = { AgentPaneReplySetting(outsideRoots: .open, remoteImages: .click) }
        let rig = Rig(model: model, folder: folder, home: home, outside: outside, project: project)
        let lookups = rig.lookups
        let projectPath = project.path
        model.workspaceRoots = {
            lookups.count += 1
            return [projectPath]
        }
        return rig
    }

    private static func ask(_ model: AgentPaneModel, _ method: String, _ params: [String: Any]) async -> [String: Any] {
        await model.respond(to: AgentPaneRequest(body: ["method": method, "params": params]))
    }

    private static func errorCode(_ reply: [String: Any]) -> String? {
        (reply["error"] as? [String: Any])?["code"] as? String
    }

    /// The control for the counter: a chat on this Mac looks its paths up, and gets their places.
    @Test func aLocalChatsInspectLooksItsPathsUp() async throws {
        let rig = try Self.rig()
        defer { try? FileManager.default.removeItem(at: rig.folder) }
        let notes = rig.project.appendingPathComponent("notes.md")
        try "hi\n".write(to: notes, atomically: true, encoding: .utf8)
        let reply = await Self.ask(rig.model, "link.inspect", ["paths": [notes.path], "urls": [String]()])
        let value = try #require(reply["value"] as? [String: Any], "\(reply)")
        #expect(((value["paths"] as? [String: Any])?[notes.path] as? [String: Any])?["place"] as? String == "root")
        #expect(rig.lookups.count > 0)
    }

    /// How a chat turns remote mid-request: the model marks it, or only its connection does.
    private static func turnRemote(_ rig: Rig, wireOnly: Bool) async throws -> Int? {
        try await turnRemote(rig.model, wireOnly: wireOnly)
    }

    /// A pane on a page that never loads anything (the menu needs only the view and its model).
    private static func view(_ rig: Rig) throws -> AgentPaneView {
        let page = rig.folder.appendingPathComponent("index.html")
        try Data("<html><body></body></html>".utf8).write(to: page)
        return try #require(AgentPaneView(model: rig.model, source: .engine(page.deletingLastPathComponent())))
    }

    /// Runs a menu item's action as AppKit does.
    private static func run(_ item: NSMenuItem) {
        _ = (item.target as? NSObject)?.perform(item.action, with: item)
    }

    /// The control: the same row in a chat that stays on this Mac saves the file.
    @Test func aLocalChatsPathMenuStillActs() async throws {
        let rig = try Self.rig()
        defer { try? FileManager.default.removeItem(at: rig.folder) }
        let notes = rig.project.appendingPathComponent("notes.md")
        try "hi\n".write(to: notes, atomically: true, encoding: .utf8)
        var saved: [URL] = []
        rig.model.replyLinks.savePathFile = { file, _, _ in saved.append(file) }
        let items = try #require(try Self.view(rig).pathMenuItems(notes.path))
        Self.run(try #require(items.first { $0.title == AgentPaneMenuStrings.saveAs }))
        #expect(saved.map { $0.resolvingSymlinksInPath().path } == [notes.resolvingSymlinksInPath().path])
    }

    /// The connection a test opened, for its cleanup.
    @MainActor private final class Opened {
        var connection: Int?
    }

    private static func turnRemote(_ model: AgentPaneModel, wireOnly: Bool, into opened: Opened) async {
        opened.connection = try? await turnRemote(model, wireOnly: wireOnly)
    }

    /// Copy reads the file after the row is picked; a chat that turns remote before the read ends
    /// puts nothing on the pasteboard.
    @Test func aCopyWhoseReadOutlivesTheChatTurningRemoteCopiesNothing() async throws {
        let rig = try Self.rig()
        defer { try? FileManager.default.removeItem(at: rig.folder) }
        let notes = rig.project.appendingPathComponent("notes.md")
        try "hi\n".write(to: notes, atomically: true, encoding: .utf8)
        var copied = 0
        #expect(await AgentPaneFileRows(copyItem: { _ in copied += 1; return true }).copy(notes))
        #expect(copied == 1)
        // Local when the row runs, remote once the read is done.
        var checks = 0
        let rows = AgentPaneFileRows(copyItem: { _ in copied += 1; return true }, allowed: {
            checks += 1
            return checks == 1
        })
        #expect(await rows.copy(notes) == false)
        #expect(copied == 1)
    }

    /// Open With ▸ Other… opens the file when the app panel answers: nothing opens once the
    /// menu's check says the chat has turned remote.
    @Test func anOpenWithPanelThatOutlivesTheChatTurningRemoteOpensNothing() {
        let router = LinkRouter()
        var menu = LinkMenu(router: router)
        var local = true
        menu.allowed = { local }
        local = false
        menu.openChosen(URL(fileURLWithPath: "/System/Applications/TextEdit.app"), for: URL(fileURLWithPath: "/tmp/notes.md"))
        #if DEBUG
        #expect(router.recorded.isEmpty)
        #endif
    }

    /// The paths a stand-in remote image loader was asked for.
    private actor Loads {
        var paths: [String] = []
        func add(_ path: String) { paths.append(path) }
    }

    private static func png() throws -> Data {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8,
                                                samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    /// The ranges a stand-in remote media reader was asked for, as `offset:length:handle`.
    private actor Ranges {
        var asked: [String] = []
        func add(_ range: String) { asked.append(range) }
    }

    /// A stand-in for the daemon's `agent-session-media` ranges (cmux-tui agent_session_media.rs):
    /// the open answers the type and a handle, each range its bytes, and no handle once a range
    /// reaches the end.
    private static func remoteVideo(_ movie: Data, ranges: Ranges) -> @Sendable (String, Int, Int, String?) async throws -> Data {
        { path, offset, length, handle in
            await ranges.add("\(path):\(offset):\(length):\(handle ?? "-")")
            let end = min(movie.count, offset + length)
            var answer: [String: Any] = ["offset": offset, "size": movie.count, "identity": "id_1",
                                         "data": movie.subdata(in: offset ..< end).base64EncodedString()]
            if handle == nil { answer["mimeType"] = "video/mp4" }
            if end < movie.count { answer["handle"] = "h_1" }
            return try JSONSerialization.data(withJSONObject: answer)
        }
    }

}
