#if DEBUG
@testable import CmuxNextAgentPane
@testable import CmuxNextCompat
import Foundation
import Testing

/// The main actor never waits on the disk for a chat's folders (https://github.com/manaflow-ai/cmux/issues/79960):
/// realpath and getattrlist in ``AcpmuxPathPolicy/canonical(_:)`` held it for up to 10.9 s, and the stat in
/// ``WorkingURL/isDirectory(_:fileManager:)`` for up to 6.8 s. Both are seams of the main-thread blocking detector,
/// so each test binds its own table: a call on the main thread shows as a site, and the paths the main actor takes
/// (a New Tab page's root, a reply's links, a chat's roots, a terminal's folder) must show none.
@MainActor @Suite(.serialized)
struct AgentPaneMainThreadFileChecksTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("main-file-checks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The sites `body` recorded on the main thread.
    private static func sites(_ body: @MainActor () async -> Void) async -> [BlockingSite] {
        let table = BlockingViolationTable(mode: .record)
        await BlockingViolationTable.$scoped.withValue(table) { await body() }
        await table.flush()
        return BlockingDetector(table: table).sites
    }

    /// The guard itself: the seams record a main-thread call, so the tests below fail if a path reaches them there.
    @Test func theFolderChecksAreSeamsOfTheBlockingDetector() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sites = await Self.sites {
            _ = AcpmuxPathPolicy.canonical(folder.path)
            _ = WorkingURL.isDirectory(folder.path)
        }
        #expect(sites.filter { $0.kind == .fileIO }.count == 2, "\(sites)")
        // Off the main thread they are free to wait.
        let offMain = await Self.sites {
            _ = await Task.detached { AcpmuxPathPolicy.canonical(folder.path) }.value
            _ = await WorkingURL.isDirectoryOffMain(folder.path)
        }
        #expect(offMain.isEmpty, "\(offMain)")
    }

    /// The home folder and the agent-home anchors are read once, off the main thread (at launch), then
    /// answered from memory: ``AgentHome/standard`` and a pane's root read no disk on the main actor.
    @Test func theAgentHomeAndAPanesRootReadNoDiskOnTheMainActor() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let home = folder.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        await Task.detached { AcpmuxPathPolicy.warmStableFolders([home.path]) }.value
        await Task.detached { AcpmuxPathPolicy.warmStableFolders(AgentHome.anchors.flatMap { [$0, ($0 as NSString).standardizingPath] }) }.value

        var root: String?
        let sites = await Self.sites {
            _ = AgentHome.standard
            root = AgentPanePrimaryRoot(answered: false, candidates: [home.path, "/project"], home: home.path).resolve()
        }
        #expect(sites.isEmpty, "\(sites)")
        #expect(root == "/project", "the home folder is never a pane's root")
    }

    /// A session's folder is made canonical where the daemon's reply is read (off the main thread), so the chat's
    /// roots, its file-open roots and a reply's links read no disk on the main actor.
    @Test func aChatsRootsAndReplyLinksReadNoDiskOnTheMainActor() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let worktree = folder.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try Data("hi".utf8).write(to: worktree.appendingPathComponent("notes.md"))
        let model = AgentPaneModel(host: NoHost())
        // What the app reads at launch (``AgentHome/warmInBackground()``): the home folder and its sensitive folders.
        await Task.detached {
            AcpmuxPathPolicy.warmStableFolders([NSHomeDirectory()])
            _ = AgentPaneTransport.isSensitiveHomeFolder("/", home: NSHomeDirectory())
        }.value
        let sessions = model.transport.sessions
        await Task.detached {
            sessions.observeFolder(["result": ["session": ["sessionId": "s", "cwd": worktree.path]]], replyTo: "_acpmux/attach")
        }.value
        model.adoptSession("s")
        sessions.add("s")
        let canonical = try #require(await Task.detached { AcpmuxPathPolicy.canonical(worktree.path) }.value)

        var roots: [String] = []
        var fileOpenRoots: [String] = []
        var reply: [String: Any] = [:]
        let sites = await Self.sites {
            roots = model.roots()
            fileOpenRoots = model.fileOpenRoots()
            reply = await model.respond(to: AgentPaneReplyRequest.inspect(paths: [worktree.path + "/notes.md", "/nowhere/\(UUID().uuidString).md"], urls: []))
        }
        #expect(sites.isEmpty, "\(sites)")
        #expect(roots.contains(canonical))
        #expect(fileOpenRoots.contains(canonical))
        let places = try #require((reply["value"] as? [String: Any])?["paths"] as? [String: Any] ?? reply["paths"] as? [String: Any])
        #expect((places[worktree.path + "/notes.md"] as? [String: Any])?["place"] as? String == "root", "\(reply)")
    }

    /// A terminal opened from a chat asks whether its folder exists on the main actor: the answer is the last one
    /// read off the main thread, and the read for the next ask starts there.
    @Test func aTerminalsFolderIsCheckedOffTheMainActor() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let gone = folder.appendingPathComponent("gone-\(UUID().uuidString)").path
        _ = await WorkingURL.isDirectoryOffMain(gone)
        var answers: [Bool] = []
        let sites = await Self.sites {
            answers = [WorkingURL.lastKnownDirectory(folder.path), WorkingURL.lastKnownDirectory(gone), WorkingURL.lastKnownDirectory("relative")]
        }
        #expect(sites.isEmpty, "\(sites)")
        #expect(answers == [true, false, false])
    }
}
#endif
